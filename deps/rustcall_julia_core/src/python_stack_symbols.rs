// Embedded in each generated wrapper that dispatches through Python.
// Both libraries are already loaded. Resolve only their own exports.
use std::ffi::{c_char, c_void, CStr};

pub(super) struct Symbols {
    pub current_task: *mut c_void,
    pub active_task_stack: *mut c_void,
    pub set_stack_protection: *mut c_void,
    pub reset_stack_protection: *mut c_void,
}

/// # Safety
/// `python_anchor` points inside the libpython linked by the caller. Both
/// libraries must outlive every use of the returned function addresses.
pub(super) unsafe fn resolve(python_anchor: *const c_void) -> Option<Symbols> {
    let (julia, python) = unsafe { platform::libraries(python_anchor)? };
    let lookup = |library, name: &CStr| {
        let ptr = unsafe { platform::symbol(library, name.as_ptr()) };
        (!ptr.is_null()).then_some(ptr)
    };
    Some(Symbols {
        current_task: lookup(julia, c"jl_get_current_task")?,
        active_task_stack: lookup(julia, c"jl_active_task_stack")?,
        set_stack_protection: lookup(python, c"PyUnstable_ThreadState_SetStackProtection")?,
        reset_stack_protection: lookup(python, c"PyUnstable_ThreadState_ResetStackProtection")?,
    })
}

#[cfg(target_os = "windows")]
mod platform {
    use super::{c_char, c_void};

    #[link(name = "kernel32")]
    extern "system" {
        fn GetModuleHandleA(name: *const c_char) -> *mut c_void;
        fn GetModuleHandleExA(flags: u32, name: *const c_char, out: *mut *mut c_void) -> i32;
        fn GetProcAddress(module: *mut c_void, name: *const c_char) -> *mut c_void;
    }

    pub(super) unsafe fn libraries(anchor: *const c_void) -> Option<(*mut c_void, *mut c_void)> {
        const FROM_ADDRESS: u32 = 0x4;
        const UNCHANGED_REFCOUNT: u32 = 0x2;
        let julia = unsafe { GetModuleHandleA(c"libjulia.dll".as_ptr()) };
        if julia.is_null() {
            return None;
        }
        let mut python = std::ptr::null_mut();
        let found = unsafe {
            GetModuleHandleExA(
                FROM_ADDRESS | UNCHANGED_REFCOUNT,
                anchor.cast(),
                &mut python,
            )
        };
        (found != 0 && !python.is_null()).then_some((julia, python))
    }

    pub(super) unsafe fn symbol(module: *mut c_void, name: *const c_char) -> *mut c_void {
        unsafe { GetProcAddress(module, name) }
    }
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
mod platform {
    use super::{c_char, c_void};
    use std::ffi::c_int;
    use std::ptr;

    #[repr(C)]
    struct DlInfo {
        dli_fname: *const c_char,
        dli_fbase: *mut c_void,
        dli_sname: *const c_char,
        dli_saddr: *mut c_void,
    }

    extern "C" {
        fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
        fn dladdr(addr: *const c_void, info: *mut DlInfo) -> c_int;
        fn dlopen(filename: *const c_char, flag: c_int) -> *mut c_void;
    }

    const RTLD_LAZY: c_int = 1;
    #[cfg(target_os = "linux")]
    const RTLD_NOLOAD: c_int = 4;
    #[cfg(target_os = "macos")]
    const RTLD_NOLOAD: c_int = 0x10;
    #[cfg(target_os = "linux")]
    const RTLD_DEFAULT: *mut c_void = ptr::null_mut();
    #[cfg(target_os = "macos")]
    const RTLD_DEFAULT: *mut c_void = -2isize as *mut c_void;

    pub(super) unsafe fn libraries(anchor: *const c_void) -> Option<(*mut c_void, *mut c_void)> {
        // Julia is visible globally. Python may only be visible to its
        // dependants, so look up the image containing the anchor.
        let mut info = DlInfo {
            dli_fname: ptr::null(),
            dli_fbase: ptr::null_mut(),
            dli_sname: ptr::null(),
            dli_saddr: ptr::null_mut(),
        };
        if unsafe { dladdr(anchor, &mut info) } == 0 || info.dli_fname.is_null() {
            return None;
        }
        let python = unsafe { dlopen(info.dli_fname, RTLD_LAZY | RTLD_NOLOAD) };
        (!python.is_null()).then_some((RTLD_DEFAULT, python))
    }

    pub(super) unsafe fn symbol(module: *mut c_void, name: *const c_char) -> *mut c_void {
        unsafe { dlsym(module, name) }
    }
}
