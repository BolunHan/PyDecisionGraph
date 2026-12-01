from uuid import UUID

from cpython.bytes cimport PyBytes_AsString, PyBytes_FromStringAndSize
from cpython.dict cimport PyDict_Contains, PyDict_GetItemWithError
from cpython.object cimport PyObject
from cpython.unicode cimport PyUnicode_AsUTF8, PyUnicode_FromString, PyUnicode_FromStringAndSize
from libc.stdint cimport uintptr_t
from libc.stdio cimport fprintf, stderr

from cbase.bytemap cimport c_bytemap_gen_seq_id

from .c_allocator_protocol cimport DCG_DEFAULT_ALLOCATOR
from .c_edge cimport AUTO_CONDITION, C_AUTO_CONDITION, EDGE_REGISTRY, NO_CONDITION, NodeEdgeCondition, dcg_node_edge_condition
from .c_var cimport VarView, c_dcg_ret_code_name, c_dcg_var_dealloc, c_dcg_var_init, c_dcg_var_pyunpack, dcg_ret_code
from ..exc import EvalFailureError, NodeTypeError


cdef inline int c_eval_hook_code(object exc):
    """The code a raised hook ends its node with: the one it carries, or the hook's own error.

    A hook hands the protocol a code two ways - returning it (a Cython hook, and a
    Python one that returns an int) or raising an EvalFailureError that carries it.
    Raising anything else is the generic hook failure, and the exception itself
    travels as the cause of what the evaluation reports.
    """
    if isinstance(exc, EvalFailureError) and exc.code:
        return <int> exc.code
    return dcg_ret_code.DCG_ERR_HOOK


cdef const size_t DCG_RENDER_BUFSIZE = 1 << 16


cdef class LogicNode:
    def __cinit__(self, *args, **kwargs):
        self.children = {}
        self.condition_to_parent = NO_CONDITION
        # self.callback_id = 0

    def __init__(self, *, str repr=None, object uid=None, **kwargs):
        raise NodeTypeError(
            f'{self.__class__.__name__} is the node base: bake has no type for a bare node yet. '
            'Build an action leaf (NoAction, LongAction, ...), a root, or an expression node.'
        )

    def __dealloc__(self):
        if self.header and self.callback_id:
            c_dcg_node_unregister_callback(self.header, self.callback_id)

        if not self.owner:
            return

        if self.header:
            c_dcg_node_free_generic(self.header)

    cdef void __ccp_dealloc__(self):
        self.owner = False

        self.callback_id      = 0
        self.eval_hook_flags  = 0
        self.c_eval_exception = None

        self.parent              = None
        self.condition_to_parent = NO_CONDITION
        self.children.clear()

        cdef uintptr_t address = <uintptr_t> self.header
        cdef PyObject* stored  = NULL
        cdef object    key

        if address and NODE_REGISTRY is not None:
            # Only this wrapper's own entry goes. Popping a sibling's entry
            # here would drop the last reference to a wrapper that may still
            # be later in the allocator's FREE dispatch - its dealloc would
            # unbind it and free the callback node the dispatch is about to
            # read. A sibling pops its own entry when its own hook runs.
            key    = <object> address
            stored = PyDict_GetItemWithError(<dict> NODE_REGISTRY, key)
            if stored == <PyObject*> self:
                NODE_REGISTRY.pop(key, None)

    @staticmethod
    cdef inline LogicNode c_from_header(dcg_node* header, bint owner=False):
        cdef LogicNode instance = LogicNode.__new__(LogicNode)
        instance.header = header
        instance.owner = owner
        instance.ccp_bind(&instance.header)  # block start - bind inside the adoption

        # The registry is keyed by the header address, so the parent is looked
        # up by ITS header - a wrapper is not an address, and a parentless node
        # has none to look up.
        cdef uintptr_t parent_addr = 0
        instance.parent = None
        if header.parent:
            parent_addr = <uintptr_t> header.parent
            if parent_addr in NODE_REGISTRY:
                instance.parent = NODE_REGISTRY[parent_addr]
        return instance

    @staticmethod
    cdef inline dcg_logic_group_manager* c_get_manager():
        if not C_LGM:
            from .c_logic_group import LGM as _LGM
            global C_LGM, LGM
            C_LGM = <dcg_logic_group_manager*> <uintptr_t> _LGM.address
            LGM = _LGM
        return C_LGM

    @staticmethod
    cdef LogicNode c_dcg_node_reconstruct(dcg_node* header, bint owner=False):
        from .c_reconstruct import c_dcg_node_reconstruct_from_address
        return c_dcg_node_reconstruct_from_address(<uintptr_t> header, owner)

    @staticmethod
    def get_manager():
        if not LGM:
            LogicNode.c_get_manager()
        return LGM

    cdef inline void c_register_node(self):
        NODE_REGISTRY[<uintptr_t> self.header] = self

        cdef int ret_code = c_dcg_node_register_callback(self.header, LogicNode.c_node_callback_event_adaptor, <void*> <PyObject*> self, &self.callback_id)
        if ret_code != dcg_ret_code.DCG_OK:
            raise RuntimeError(f'c_dcg_node_register_callback failed with err code: {ret_code}')

        self.c_bind_eval_callback()

    # === Cython Internal Eval Binding ===

    @staticmethod
    cdef inline int c_pre_eval_callback_adaptor(dcg_node* node, void* user_data) noexcept:
        cdef LogicNode wrapper = <LogicNode> <PyObject*> user_data
        cdef uint32_t flags = wrapper.eval_hook_flags
        cdef int ret_code = dcg_ret_code.DCG_OK
        cdef object result = None

        if flags & (dcg_eval_override_flag.DCG_EVAL_CDEF_OVERRIDE << dcg_node_hook_type.DCG_HOOK_PRE_EVAL):
            try:
                ret_code = wrapper.c_pre_eval_fn()
            except BaseException as exc:
                wrapper.c_eval_exception = exc
                return c_eval_hook_code(exc)
            if ret_code != dcg_ret_code.DCG_OK:
                return ret_code
        if flags & (dcg_eval_override_flag.DCG_EVAL_PY_OVERRIDE << dcg_node_hook_type.DCG_HOOK_PRE_EVAL):
            try:
                result = wrapper.pre_eval_fn()
            except BaseException as exc:
                wrapper.c_eval_exception = exc
                return c_eval_hook_code(exc)
            return dcg_ret_code.DCG_OK if result is None else <int> result
        return dcg_ret_code.DCG_OK

    @staticmethod
    cdef inline int c_eval_fn_callback_adaptor(dcg_node* node, void* user_data) noexcept:
        cdef LogicNode wrapper = <LogicNode> <PyObject*> user_data
        cdef uint32_t flags = wrapper.eval_hook_flags
        cdef int ret_code = dcg_ret_code.DCG_OK
        cdef object result = None

        if flags & (dcg_eval_override_flag.DCG_EVAL_CDEF_OVERRIDE << dcg_node_hook_type.DCG_HOOK_EVAL):
            try:
                ret_code = wrapper.c_eval_fn()
            except BaseException as exc:
                wrapper.c_eval_exception = exc
                return c_eval_hook_code(exc)
            if ret_code != dcg_ret_code.DCG_OK:
                return ret_code
        if flags & (dcg_eval_override_flag.DCG_EVAL_PY_OVERRIDE << dcg_node_hook_type.DCG_HOOK_EVAL):
            try:
                result = wrapper.eval_fn()
            except BaseException as exc:
                wrapper.c_eval_exception = exc
                return c_eval_hook_code(exc)
            return dcg_ret_code.DCG_OK if result is None else <int> result
        return dcg_ret_code.DCG_OK

    @staticmethod
    cdef inline int c_post_eval_callback_adaptor(dcg_node* node, void* user_data) noexcept:
        cdef LogicNode wrapper = <LogicNode> <PyObject*> user_data
        cdef uint32_t flags = wrapper.eval_hook_flags
        cdef int ret_code = dcg_ret_code.DCG_OK
        cdef object result = None

        if flags & (dcg_eval_override_flag.DCG_EVAL_CDEF_OVERRIDE << dcg_node_hook_type.DCG_HOOK_POST_EVAL):
            try:
                ret_code = wrapper.c_post_eval_fn()
            except BaseException as exc:
                wrapper.c_eval_exception = exc
                return c_eval_hook_code(exc)
            if ret_code != dcg_ret_code.DCG_OK:
                return ret_code
        if flags & (dcg_eval_override_flag.DCG_EVAL_PY_OVERRIDE << dcg_node_hook_type.DCG_HOOK_POST_EVAL):
            try:
                result = wrapper.post_eval_fn()
            except BaseException as exc:
                wrapper.c_eval_exception = exc
                return c_eval_hook_code(exc)
            return dcg_ret_code.DCG_OK if result is None else <int> result
        return dcg_ret_code.DCG_OK

    cdef int c_pre_eval_fn(self):
        return dcg_ret_code.DCG_OK

    cdef int c_eval_fn(self):
        return dcg_ret_code.DCG_OK

    cdef int c_post_eval_fn(self):
        return dcg_ret_code.DCG_OK

    cdef void c_bind_eval_callback(self):
        if not self.header:
            return

        cdef bytes class_name = type(self).__name__.encode()
        cdef uint32_t flags = 0
        if <void*> self.c_pre_eval_fn != <void*> LogicNode.c_pre_eval_fn:
            flags |= dcg_eval_override_flag.DCG_EVAL_CDEF_OVERRIDE << dcg_node_hook_type.DCG_HOOK_PRE_EVAL
        if <void*> self.c_eval_fn != <void*> LogicNode.c_eval_fn:
            flags |= dcg_eval_override_flag.DCG_EVAL_CDEF_OVERRIDE << dcg_node_hook_type.DCG_HOOK_EVAL
        if <void*> self.c_post_eval_fn != <void*> LogicNode.c_post_eval_fn:
            flags |= dcg_eval_override_flag.DCG_EVAL_CDEF_OVERRIDE << dcg_node_hook_type.DCG_HOOK_POST_EVAL

        if type(self).pre_eval_fn is not getattr(LogicNode, 'pre_eval_fn'):
            flags |= dcg_eval_override_flag.DCG_EVAL_PY_OVERRIDE << dcg_node_hook_type.DCG_HOOK_PRE_EVAL
        if type(self).eval_fn is not getattr(LogicNode, 'eval_fn'):
            flags |= dcg_eval_override_flag.DCG_EVAL_PY_OVERRIDE << dcg_node_hook_type.DCG_HOOK_EVAL
        if type(self).post_eval_fn is not getattr(LogicNode, 'post_eval_fn'):
            flags |= dcg_eval_override_flag.DCG_EVAL_PY_OVERRIDE << dcg_node_hook_type.DCG_HOOK_POST_EVAL

        if not flags:
            return

        if not self.owner:
            fprintf(
                stderr,
                '[DCG] c_bind_eval_callback: %s at %p overrides an eval hook, but the wrapper was built with owner=False and does not own the node - the hook is not installed\n',
                <const char*> class_name, <const void*> self.header
            )
            return

        self.eval_hook_flags = flags
        cdef int ret_code = 0

        if flags & ((dcg_eval_override_flag.DCG_EVAL_CDEF_OVERRIDE | dcg_eval_override_flag.DCG_EVAL_PY_OVERRIDE) << dcg_node_hook_type.DCG_HOOK_PRE_EVAL):
            ret_code = c_dcg_node_register_eval_hook(self.header, dcg_node_hook_type.DCG_HOOK_PRE_EVAL, LogicNode.c_pre_eval_callback_adaptor, <void*> <PyObject*> self)
            if ret_code != dcg_ret_code.DCG_OK:
                raise RuntimeError(f'c_dcg_node_register_eval_hook failed with err code: {ret_code}')
        if flags & ((dcg_eval_override_flag.DCG_EVAL_CDEF_OVERRIDE | dcg_eval_override_flag.DCG_EVAL_PY_OVERRIDE) << dcg_node_hook_type.DCG_HOOK_EVAL):
            ret_code = c_dcg_node_register_eval_hook(self.header, dcg_node_hook_type.DCG_HOOK_EVAL, LogicNode.c_eval_fn_callback_adaptor, <void*> <PyObject*> self)
            if ret_code != dcg_ret_code.DCG_OK:
                raise RuntimeError(f'c_dcg_node_register_eval_hook failed with err code: {ret_code}')
        if flags & ((dcg_eval_override_flag.DCG_EVAL_CDEF_OVERRIDE | dcg_eval_override_flag.DCG_EVAL_PY_OVERRIDE) << dcg_node_hook_type.DCG_HOOK_POST_EVAL):
            ret_code = c_dcg_node_register_eval_hook(self.header, dcg_node_hook_type.DCG_HOOK_POST_EVAL, LogicNode.c_post_eval_callback_adaptor, <void*> <PyObject*> self)
            if ret_code != dcg_ret_code.DCG_OK:
                raise RuntimeError(f'c_dcg_node_register_eval_hook failed with err code: {ret_code}')

    @staticmethod
    cdef list c_eval_stage_name_list(dcg_eval_stage stage):
        cdef list names = []
        if stage & dcg_eval_stage.DCG_EVAL_STAGE_PRE_EVAL:
            names.append('pre')
        if stage & dcg_eval_stage.DCG_EVAL_STAGE_EVAL:
            names.append('eval')
        if stage & dcg_eval_stage.DCG_EVAL_STAGE_POST_EVAL:
            names.append('post')
        if stage & dcg_eval_stage.DCG_EVAL_STAGE_DONE:
            names.append('done')
        return names

    @staticmethod
    cdef str c_eval_stage_names(dcg_eval_stage stage):
        cdef list names = LogicNode.c_eval_stage_name_list(stage)
        return ', '.join(names) if names else 'none'

    @staticmethod
    cdef str c_eval_failed_stage_name(dcg_eval_stage stage):
        """The stage a failure stopped at, read off the mask of what completed.

        A failure that happened AT a stage is a stage that did not complete, and
        the protocol walks them in order - so the first one missing from the mask
        is where it stopped. None when the mask says the node got through all of
        them, which is not a failure a node reports.
        """
        if not (stage & dcg_eval_stage.DCG_EVAL_STAGE_PRE_EVAL):
            return 'pre'
        if not (stage & dcg_eval_stage.DCG_EVAL_STAGE_EVAL):
            return 'eval'
        if not (stage & dcg_eval_stage.DCG_EVAL_STAGE_POST_EVAL):
            return 'post'
        return None

    @staticmethod
    cdef str c_eval_source_name(dcg_eval_stage stage):
        """What was running, read off the same mask that says how far it got.

        The two questions a failure asks - which stage, and what was running - are
        read from one word: the producer bits are the eval stage's own, and a node
        that never got that far has the stage itself for an answer, because the pre
        and post hooks produce no value - what ran there IS the hook.
        """
        cdef str failed_at = LogicNode.c_eval_failed_stage_name(stage)
        if failed_at == 'pre':
            return 'pre_hook'
        if failed_at == 'post':
            return 'post_hook'
        if stage & dcg_eval_stage.DCG_EVAL_STAGE_HOOK:
            return 'hook'
        if stage & dcg_eval_stage.DCG_EVAL_STAGE_TYPE_RULE:
            return 'type_rule'
        if stage & dcg_eval_stage.DCG_EVAL_STAGE_BUILTIN:
            return 'builtin'
        return None

    cdef void c_check_eval_code(self, int ret_code, dcg_node* subject=NULL):
        """Report a failed evaluation as an EvalFailureError - the one place it is built.

        Every door that evaluates a node comes through here, so a failure reports
        the same things whichever one asked: the node that refused, the code it
        ended with, the stage that failed, what was running (the built-in rule, the
        rule the node's type installed, or a hook), and the run it happened in.

        WHERE it stopped is the failing node's own state, not this wrapper's: in a
        walk the node that reported the code is the one whose stages say how far it
        got, and a root that reached it is not the node that refused.

        A hook's own exception - kept by the adapter that caught it - becomes the
        CAUSE of this one, so nothing the hook said is lost and the code the node
        ends with is still the protocol's to name.
        """
        if ret_code == dcg_ret_code.DCG_OK:
            return

        cdef object cause = self.c_eval_exception
        self.c_eval_exception = None

        cdef dcg_node*          failed    = subject if subject else self.header
        cdef dcg_node_eval_ctx* ctx       = &failed.eval_ctx
        cdef str                code      = PyUnicode_FromString(c_dcg_ret_code_name(<dcg_ret_code> ret_code))
        cdef str                run       = f'run {ctx.eval_seq_id:#0x}' if ctx.eval_seq_id else 'no run'
        cdef str                text      = PyUnicode_FromString(failed.repr) if failed.repr else 'unrepr'
        cdef str                type_str  = PyUnicode_FromString(c_dcg_node_type_name(failed.ntype))
        cdef object             failed_at = LogicNode.c_eval_failed_stage_name(ctx.stage)
        cdef object             source    = LogicNode.c_eval_source_name(ctx.stage)
        cdef str                stopped   = f'; stopped at {failed_at} in {source}' if failed_at and source else ''

        raise EvalFailureError(
            f'{type_str}({text!r}) at {<uintptr_t> failed:#0x} failed to evaluate: {code} ({ret_code}); '
            f'stages completed: {LogicNode.c_eval_stage_names(ctx.stage)}; {run}{stopped}',
            code=ret_code,
            code_name=code,
            node=NODE_REGISTRY[<uintptr_t> failed],
            node_type=type_str,
            node_repr=text,
            address=<uintptr_t> failed,
            source=source,
            failed_at=failed_at,
            stages=tuple(LogicNode.c_eval_stage_name_list(ctx.stage)),
            run_id=ctx.eval_seq_id,
        ) from cause

    # === Cython Internal Binding ===

    @staticmethod
    cdef void c_node_callback_event_adaptor(dcg_node_event event, dcg_node* node, dcg_node* subject, uint64_t seq_id, void* user_data) noexcept:
        if not node or not user_data:
            return

        cdef LogicNode wrapper = <LogicNode> <PyObject*> user_data
        cdef LogicNode child
        cdef NodeEdgeCondition condition

        if wrapper.children is None:
            # The cyclic GC clears the Python fields before the object's
            # dealloc runs, and a block freed in that window still calls this
            # callback. There is no state left to update: the wrapper is on
            # its way out.
            return

        if event == DCG_NODE_EVENT_CHILD_ADDED or event == DCG_NODE_EVENT_CHILD_UPDATED:
            child = NODE_REGISTRY[<uintptr_t> subject]
            condition = EDGE_REGISTRY[<uintptr_t> subject.condition_to_parent]
            wrapper.children[condition] = child
            child.parent = wrapper
            child.condition_to_parent = condition
        elif event == DCG_NODE_EVENT_CHILD_REMOVED:
            for condition, child in wrapper.children.items():
                if <uintptr_t> child.header == <uintptr_t> subject:
                    break
            else:
                raise BufferError(f'Node {<uintptr_t> node:#0x} not found!')
            wrapper.children.pop(condition)
            child = NODE_REGISTRY[<uintptr_t> subject]
            child.parent = None
            child.condition_to_parent = NO_CONDITION
        elif event == DCG_NODE_EVENT_CHILD_CLEARED:
            wrapper.children.clear()

    cdef void c_append(self, dcg_node* child, dcg_node_edge_condition* condition):
        cdef int ret_code = c_dcg_node_append(self.header, child, condition)
        if ret_code != dcg_ret_code.DCG_OK:
            raise RuntimeError(f'c_dcg_node_append failed with err code: {ret_code}')

    cdef void c_replace(self, dcg_node* old_node, dcg_node* new_node):
        cdef int ret_code = c_dcg_node_replace(old_node, new_node)
        if ret_code != dcg_ret_code.DCG_OK:
            raise RuntimeError(f'c_dcg_node_replace failed with err code: {ret_code}')

    cdef void c_detach(self):
        cdef int ret_code = c_dcg_node_unlink(self.header)
        if ret_code != dcg_ret_code.DCG_OK:
            raise RuntimeError(f'c_dcg_node_unlink failed with err code: {ret_code}')

    cdef str c_render(self, int max_depth, bint show_labels, bint show_out, str style):
        cdef dcg_render_opts opts
        cdef size_t cap = DCG_RENDER_BUFSIZE
        cdef int ret
        cdef bytes buffer
        cdef char* out

        c_dcg_render_opts_default(&opts)
        opts.max_depth = max_depth
        opts.show_labels = show_labels
        opts.show_out = show_out
        opts.style = DCG_RENDER_UNICODE if style == 'unicode' else DCG_RENDER_ASCII

        buffer = PyBytes_FromStringAndSize(NULL, <Py_ssize_t> cap)
        out = PyBytes_AsString(buffer)
        ret = c_dcg_node_render_to_string(self.header, out, cap, &opts)
        if ret == dcg_ret_code.DCG_ERR_FULL:
            raise BufferError(f'The render does not fit the {cap}-byte buffer.')
        if ret < 0:
            raise RuntimeError(f'c_dcg_node_render_to_string failed with err code: {ret}')
        return PyUnicode_FromStringAndSize(out, ret)

    # === Python Dunders ===

    def __repr__(self):
        if not self.header:
            return f'<{self.__class__.__name__} (Uninitialized)>'
        return f'<{self.__class__.__name__}({self.repr!r})>'

    def __rshift__(self, LogicNode other):
        self.c_append(other.header, C_AUTO_CONDITION)
        return other

    def __enter__(self):
        cdef int ret_code = c_dcg_lgm_enter_node(LogicNode.c_get_manager(), self.header)
        if ret_code != dcg_ret_code.DCG_OK:
            raise RuntimeError(f'c_dcg_lgm_enter_node failed with err code: {ret_code}')
        self.get_manager().node_stack_append(self)
        return self

    def __exit__(self, exc_type, exc_value, traceback):
        cdef int ret_code = c_dcg_lgm_exit_node(LogicNode.c_get_manager(), self.header)
        if ret_code != dcg_ret_code.DCG_OK:
            raise RuntimeError(f'c_dcg_lgm_exit_node failed with err code: {ret_code}')
        self.get_manager().node_stack_pop(self)
        return False

    # === Python Interfaces ===

    def append(self, LogicNode child, NodeEdgeCondition condition=AUTO_CONDITION):
        self.c_append(child.header, condition.header if condition is not None else C_AUTO_CONDITION)

    def overwrite(self, LogicNode new_node, NodeEdgeCondition condition):
        cdef LogicNode original = self.children.get(condition)
        if original is None:
            raise KeyError(f'Edge {condition} not registered, cannot overwrite.')
        self.c_replace(original.header, new_node.header)

    def replace(self, LogicNode original_node, LogicNode new_node):
        self.c_replace(original_node.header, new_node.header)

    def detach(self):
        self.c_detach()

    def label(self, str name):
        cdef int ret_code = c_dcg_node_add_label(self.header, PyUnicode_AsUTF8(name))
        if ret_code != dcg_ret_code.DCG_OK:
            raise RuntimeError(f'c_dcg_node_add_label failed with err code: {ret_code}')

    def unlabel(self, str name):
        cdef int ret_code = c_dcg_node_remove_label(self.header, PyUnicode_AsUTF8(name))
        if ret_code != dcg_ret_code.DCG_OK:
            raise RuntimeError(f'c_dcg_node_remove_label failed with err code: {ret_code}')

    def has_label(self, str name):
        return bool(c_dcg_node_has_label(self.header, PyUnicode_AsUTF8(name)))

    def render(self, int max_depth=0, bint show_labels=True, bint show_out=False, str style='unicode'):
        return self.c_render(max_depth, show_labels, show_out, style)

    def validate(self):
        cdef dcg_validate_report report
        if c_dcg_node_validate(self.header, &report):
            return None
        return report.code, report.errors, report.nodes, report.depth

    # === Eval Protocol ===

    def pre_eval_fn(self):
        pass

    def eval_fn(self):
        pass

    def post_eval_fn(self):
        pass

    cdef void c_eval(self):
        if not self.header:
            raise RuntimeError(f'<{self.__class__.__name__}> not initialized!')
        self.c_check_eval_code(c_dcg_node_eval(self.header))

    def eval(self):
        self.c_eval()
        return c_dcg_var_pyunpack(&self.header.out)

    def dry_run(self):
        if not self.header:
            raise RuntimeError(f'<{self.__class__.__name__}> not initialized!')

        cdef dcg_var_t value
        c_dcg_var_init(&value)

        cdef int    ret_code = c_dcg_node_dryrun(self.header, &value)
        cdef object answer   = c_dcg_var_pyunpack(&value)
        c_dcg_var_dealloc(&value)

        if ret_code != dcg_ret_code.DCG_OK:
            self.c_check_eval_code(ret_code)
        return answer

    property eval_hooks:
        def __get__(self):
            if not self.header:
                raise RuntimeError(f'<{self.__class__.__name__}> not initialized!')

            cdef uint32_t flags = self.eval_hook_flags
            cdef list installed = []

            if flags & (dcg_eval_override_flag.DCG_EVAL_CDEF_OVERRIDE << dcg_node_hook_type.DCG_HOOK_PRE_EVAL):
                installed.append('c_pre_eval_fn')
            if flags & (dcg_eval_override_flag.DCG_EVAL_PY_OVERRIDE << dcg_node_hook_type.DCG_HOOK_PRE_EVAL):
                installed.append('pre_eval_fn')
            if flags & (dcg_eval_override_flag.DCG_EVAL_CDEF_OVERRIDE << dcg_node_hook_type.DCG_HOOK_EVAL):
                installed.append('c_eval_fn')
            if flags & (dcg_eval_override_flag.DCG_EVAL_PY_OVERRIDE << dcg_node_hook_type.DCG_HOOK_EVAL):
                installed.append('eval_fn')
            if flags & (dcg_eval_override_flag.DCG_EVAL_CDEF_OVERRIDE << dcg_node_hook_type.DCG_HOOK_POST_EVAL):
                installed.append('c_post_eval_fn')
            if flags & (dcg_eval_override_flag.DCG_EVAL_PY_OVERRIDE << dcg_node_hook_type.DCG_HOOK_POST_EVAL):
                installed.append('post_eval_fn')
            return tuple(installed)

    # === Python Properties ===

    property repr:
        def __get__(self):
            if not self.header:
                raise RuntimeError(f'<{self.__class__.__name__}> not initialized!')
            if not self.header.repr:
                return None
            return PyUnicode_FromString(self.header.repr)

    property type:
        def __get__(self):
            if not self.header:
                raise RuntimeError(f'<{self.__class__.__name__}> not initialized!')
            return PyUnicode_FromString(c_dcg_node_type_name(self.header.ntype))

    property uuid:
        def __get__(self):
            if not self.header:
                raise RuntimeError(f'<{self.__class__.__name__}> not initialized!')
            return UUID(bytes=self.header.uid[:16])

    property autogen:
        def __get__(self):
            if not self.header:
                raise RuntimeError(f'<{self.__class__.__name__}> not initialized!')
            return bool(self.header.autogen)

    property is_leaf:
        def __get__(self):
            if not self.header:
                raise RuntimeError(f'<{self.__class__.__name__}> not initialized!')
            return c_dcg_node_is_leaf(self.header)

    property labels:
        def __get__(self):
            cdef list out = []
            if not self.header:
                raise RuntimeError(f'<{self.__class__.__name__}> not initialized!')
            cdef dcg_node_label* entry = self.header.labels
            while entry != NULL:
                if entry.label != NULL:
                    out.append(PyUnicode_FromString(entry.label))
                entry = entry.next
            return out

    property size:
        def __get__(self):
            if not self.header:
                raise RuntimeError(f'<{self.__class__.__name__}> not initialized!')
            return c_dcg_node_subtree_size(self.header)

    property out:
        def __get__(self):
            if not self.header:
                raise RuntimeError(f'<{self.__class__.__name__}> not initialized!')
            return VarView.c_from_header(&self.header.out)

    property address:
        def __get__(self):
            if not self.header:
                raise RuntimeError(f'<{self.__class__.__name__}> not initialized!')
            return <uintptr_t> self.header


cdef class PlaceholderNode(LogicNode):
    def __init__(self, **kwargs):
        cdef dcg_node* node = c_dcg_node_new_placeholder(DCG_DEFAULT_ALLOCATOR)
        if not node:
            raise MemoryError('Failed to allocate a PlaceholderNode.')

        self.header = node
        self.owner = True
        self.ccp_bind(&self.header)
        self.c_register_node()


cdef class LogicNodeRegistry(BoundByteMap):
    @staticmethod
    cdef LogicNodeRegistry c_from_header(bytemap* header, bint owner=False):
        cdef LogicNodeRegistry instance = LogicNodeRegistry.__new__(LogicNodeRegistry)
        instance.owner = owner
        instance.seq_id = c_bytemap_gen_seq_id(<void*> instance)
        instance.c_bind(header)
        return instance

    cdef const char* c_serialize_key(self, object obj, size_t* key_len):
        # A header address is provided in format of int (uintptr_t)
        if isinstance(obj, int):
            self._ws_key_buf = <void*> <uintptr_t> obj
            if key_len:
                key_len[0] = sizeof(void*)
            return <const char*> &self._ws_key_buf
        return BoundByteMap.c_serialize_key(self, obj, key_len)

    cdef object c_deserialize_key(self, const char* key, size_t key_len):
        return <uintptr_t> <void*> key

    cdef const char* c_serialize_value(self, object obj, size_t* value_len):
        cdef LogicNode node = <LogicNode> obj
        self._ws_ptr = <void*> node.header
        if value_len:
            value_len[0] = sizeof(void*)
        return <const char*> &self._ws_ptr

    cdef object c_deserialize_value(self, const char* value, size_t value_len):
        cdef void** vp = <void**> value
        cdef dcg_node* node = <dcg_node*> vp[0]
        if not node:
            return None
        return LogicNode.c_dcg_node_reconstruct(node)

    def __getitem__(self, uintptr_t key):
        cdef int ret_code = PyDict_Contains(<dict> self, key)
        if ret_code == 0:
            return LogicNode.c_dcg_node_reconstruct(<dcg_node*> <uintptr_t> key)
        return super().__getitem__(key)

# Local Cached LGM Pointer
cdef dcg_logic_group_manager* C_LGM = NULL
cdef object LGM = None

cdef LogicNodeRegistry NODE_REGISTRY = LogicNodeRegistry()
globals()['NODE_REGISTRY'] = NODE_REGISTRY
