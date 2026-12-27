// Rust helper functions for RustCall.jl ownership types
// These functions provide FFI-safe wrappers for Box, Rc, Arc, and Vec.

use std::ffi::c_void;
use std::rc::Rc;
use std::sync::Arc;

// ============================================================================
// Box<T> helpers
// ============================================================================

/// Create a Box<i32> from a value
#[no_mangle]
pub extern "C" fn rust_box_new_i32(value: i32) -> *mut c_void {
    Box::into_raw(Box::new(value)) as *mut c_void
}

/// Create a Box<i64> from a value
#[no_mangle]
pub extern "C" fn rust_box_new_i64(value: i64) -> *mut c_void {
    Box::into_raw(Box::new(value)) as *mut c_void
}

/// Create a Box<f32> from a value
#[no_mangle]
pub extern "C" fn rust_box_new_f32(value: f32) -> *mut c_void {
    Box::into_raw(Box::new(value)) as *mut c_void
}

/// Create a Box<f64> from a value
#[no_mangle]
pub extern "C" fn rust_box_new_f64(value: f64) -> *mut c_void {
    Box::into_raw(Box::new(value)) as *mut c_void
}

/// Create a Box<bool> from a value
#[no_mangle]
pub extern "C" fn rust_box_new_bool(value: bool) -> *mut c_void {
    Box::into_raw(Box::new(value)) as *mut c_void
}

/// Drop a Box<i32>
///
/// # Safety
///
/// `ptr` must be null or a pointer returned by `rust_box_new_i32` that has not
/// been dropped yet. The pointer is invalid afterwards.
#[no_mangle]
pub unsafe extern "C" fn rust_box_drop_i32(ptr: *mut c_void) {
    if !ptr.is_null() {
        let _ = Box::from_raw(ptr as *mut i32);
    }
}

/// Drop a Box<i64>
///
/// # Safety
///
/// `ptr` must be null or a pointer returned by `rust_box_new_i64` that has not
/// been dropped yet. The pointer is invalid afterwards.
#[no_mangle]
pub unsafe extern "C" fn rust_box_drop_i64(ptr: *mut c_void) {
    if !ptr.is_null() {
        let _ = Box::from_raw(ptr as *mut i64);
    }
}

/// Drop a Box<f32>
///
/// # Safety
///
/// `ptr` must be null or a pointer returned by `rust_box_new_f32` that has not
/// been dropped yet. The pointer is invalid afterwards.
#[no_mangle]
pub unsafe extern "C" fn rust_box_drop_f32(ptr: *mut c_void) {
    if !ptr.is_null() {
        let _ = Box::from_raw(ptr as *mut f32);
    }
}

/// Drop a Box<f64>
///
/// # Safety
///
/// `ptr` must be null or a pointer returned by `rust_box_new_f64` that has not
/// been dropped yet. The pointer is invalid afterwards.
#[no_mangle]
pub unsafe extern "C" fn rust_box_drop_f64(ptr: *mut c_void) {
    if !ptr.is_null() {
        let _ = Box::from_raw(ptr as *mut f64);
    }
}

/// Drop a Box<bool>
///
/// # Safety
///
/// `ptr` must be null or a pointer returned by `rust_box_new_bool` that has not
/// been dropped yet. The pointer is invalid afterwards.
#[no_mangle]
pub unsafe extern "C" fn rust_box_drop_bool(ptr: *mut c_void) {
    if !ptr.is_null() {
        let _ = Box::from_raw(ptr as *mut bool);
    }
}

// ============================================================================
// Rc<T> helpers (single-threaded reference counting)
// ============================================================================

/// Create an Rc<i32> from a value
#[no_mangle]
pub extern "C" fn rust_rc_new_i32(value: i32) -> *mut c_void {
    Rc::into_raw(Rc::new(value)) as *mut c_void
}

/// Create an Rc<i64> from a value
#[no_mangle]
pub extern "C" fn rust_rc_new_i64(value: i64) -> *mut c_void {
    Rc::into_raw(Rc::new(value)) as *mut c_void
}

/// Create an Rc<f32> from a value
#[no_mangle]
pub extern "C" fn rust_rc_new_f32(value: f32) -> *mut c_void {
    Rc::into_raw(Rc::new(value)) as *mut c_void
}

/// Create an Rc<f64> from a value
#[no_mangle]
pub extern "C" fn rust_rc_new_f64(value: f64) -> *mut c_void {
    Rc::into_raw(Rc::new(value)) as *mut c_void
}

/// Clone an Rc<i32> (increment reference count)
///
/// # Safety
///
/// `ptr` must be null or a live pointer returned by `rust_rc_new_i32` or
/// `rust_rc_clone_i32` whose reference has not been dropped. The returned
/// pointer is a new reference and must be dropped on its own.
/// An `Rc` is not thread-safe: the clones and drops of one allocation must not
/// run concurrently.
#[no_mangle]
pub unsafe extern "C" fn rust_rc_clone_i32(ptr: *mut c_void) -> *mut c_void {
    if ptr.is_null() {
        return std::ptr::null_mut();
    }
    // Reconstruct Rc from raw pointer, clone it, then return new raw pointer
    let rc = Rc::from_raw(ptr as *const i32);
    let cloned = Rc::clone(&rc);
    std::mem::forget(rc); // Keep original reference alive
    Rc::into_raw(cloned) as *mut c_void
}

/// Clone an Rc<i64> (increment reference count)
///
/// # Safety
///
/// `ptr` must be null or a live pointer returned by `rust_rc_new_i64` or
/// `rust_rc_clone_i64` whose reference has not been dropped. The returned
/// pointer is a new reference and must be dropped on its own.
/// An `Rc` is not thread-safe: the clones and drops of one allocation must not
/// run concurrently.
#[no_mangle]
pub unsafe extern "C" fn rust_rc_clone_i64(ptr: *mut c_void) -> *mut c_void {
    if ptr.is_null() {
        return std::ptr::null_mut();
    }
    let rc = Rc::from_raw(ptr as *const i64);
    let cloned = Rc::clone(&rc);
    std::mem::forget(rc); // Keep original reference alive
    Rc::into_raw(cloned) as *mut c_void
}

/// Clone an Rc<f32> (increment reference count)
///
/// # Safety
///
/// `ptr` must be null or a live pointer returned by `rust_rc_new_f32` or
/// `rust_rc_clone_f32` whose reference has not been dropped. The returned
/// pointer is a new reference and must be dropped on its own.
/// An `Rc` is not thread-safe: the clones and drops of one allocation must not
/// run concurrently.
#[no_mangle]
pub unsafe extern "C" fn rust_rc_clone_f32(ptr: *mut c_void) -> *mut c_void {
    if ptr.is_null() {
        return std::ptr::null_mut();
    }
    let rc = Rc::from_raw(ptr as *const f32);
    let cloned = Rc::clone(&rc);
    std::mem::forget(rc);
    Rc::into_raw(cloned) as *mut c_void
}

/// Clone an Rc<f64> (increment reference count)
///
/// # Safety
///
/// `ptr` must be null or a live pointer returned by `rust_rc_new_f64` or
/// `rust_rc_clone_f64` whose reference has not been dropped. The returned
/// pointer is a new reference and must be dropped on its own.
/// An `Rc` is not thread-safe: the clones and drops of one allocation must not
/// run concurrently.
#[no_mangle]
pub unsafe extern "C" fn rust_rc_clone_f64(ptr: *mut c_void) -> *mut c_void {
    if ptr.is_null() {
        return std::ptr::null_mut();
    }
    let rc = Rc::from_raw(ptr as *const f64);
    let cloned = Rc::clone(&rc);
    std::mem::forget(rc);
    Rc::into_raw(cloned) as *mut c_void
}

/// Drop an Rc<i32> (decrement reference count)
///
/// # Safety
///
/// `ptr` must be null or a live pointer returned by `rust_rc_new_i32` or
/// `rust_rc_clone_i32`, dropped at most once; it is invalid afterwards.
/// An `Rc` is not thread-safe: the clones and drops of one allocation must not
/// run concurrently.
#[no_mangle]
pub unsafe extern "C" fn rust_rc_drop_i32(ptr: *mut c_void) {
    if !ptr.is_null() {
        let _ = Rc::from_raw(ptr as *const i32);
    }
}

/// Drop an Rc<i64> (decrement reference count)
///
/// # Safety
///
/// `ptr` must be null or a live pointer returned by `rust_rc_new_i64` or
/// `rust_rc_clone_i64`, dropped at most once; it is invalid afterwards.
/// An `Rc` is not thread-safe: the clones and drops of one allocation must not
/// run concurrently.
#[no_mangle]
pub unsafe extern "C" fn rust_rc_drop_i64(ptr: *mut c_void) {
    if !ptr.is_null() {
        let _ = Rc::from_raw(ptr as *const i64);
    }
}

/// Drop an Rc<f32> (decrement reference count)
///
/// # Safety
///
/// `ptr` must be null or a live pointer returned by `rust_rc_new_f32` or
/// `rust_rc_clone_f32`, dropped at most once; it is invalid afterwards.
/// An `Rc` is not thread-safe: the clones and drops of one allocation must not
/// run concurrently.
#[no_mangle]
pub unsafe extern "C" fn rust_rc_drop_f32(ptr: *mut c_void) {
    if !ptr.is_null() {
        let _ = Rc::from_raw(ptr as *const f32);
    }
}

/// Drop an Rc<f64> (decrement reference count)
///
/// # Safety
///
/// `ptr` must be null or a live pointer returned by `rust_rc_new_f64` or
/// `rust_rc_clone_f64`, dropped at most once; it is invalid afterwards.
/// An `Rc` is not thread-safe: the clones and drops of one allocation must not
/// run concurrently.
#[no_mangle]
pub unsafe extern "C" fn rust_rc_drop_f64(ptr: *mut c_void) {
    if !ptr.is_null() {
        let _ = Rc::from_raw(ptr as *const f64);
    }
}

// ============================================================================
// Arc<T> helpers (thread-safe atomic reference counting)
// ============================================================================

/// Create an Arc<i32> from a value
#[no_mangle]
pub extern "C" fn rust_arc_new_i32(value: i32) -> *mut c_void {
    Arc::into_raw(Arc::new(value)) as *mut c_void
}

/// Create an Arc<i64> from a value
#[no_mangle]
pub extern "C" fn rust_arc_new_i64(value: i64) -> *mut c_void {
    Arc::into_raw(Arc::new(value)) as *mut c_void
}

/// Create an Arc<f32> from a value
#[no_mangle]
pub extern "C" fn rust_arc_new_f32(value: f32) -> *mut c_void {
    Arc::into_raw(Arc::new(value)) as *mut c_void
}

/// Create an Arc<f64> from a value
#[no_mangle]
pub extern "C" fn rust_arc_new_f64(value: f64) -> *mut c_void {
    Arc::into_raw(Arc::new(value)) as *mut c_void
}

/// Clone an Arc<i32> (increment reference count)
///
/// # Safety
///
/// `ptr` must be null or a live pointer returned by `rust_arc_new_i32` or
/// `rust_arc_clone_i32` whose reference has not been dropped. The returned
/// pointer is a new reference and must be dropped on its own.
#[no_mangle]
pub unsafe extern "C" fn rust_arc_clone_i32(ptr: *mut c_void) -> *mut c_void {
    if ptr.is_null() {
        return std::ptr::null_mut();
    }
    // Reconstruct Arc from raw pointer, clone it, then return new raw pointer
    let arc = Arc::from_raw(ptr as *const i32);
    let cloned = Arc::clone(&arc);
    std::mem::forget(arc); // Keep original reference alive
    Arc::into_raw(cloned) as *mut c_void
}

/// Clone an Arc<i64> (increment reference count)
///
/// # Safety
///
/// `ptr` must be null or a live pointer returned by `rust_arc_new_i64` or
/// `rust_arc_clone_i64` whose reference has not been dropped. The returned
/// pointer is a new reference and must be dropped on its own.
#[no_mangle]
pub unsafe extern "C" fn rust_arc_clone_i64(ptr: *mut c_void) -> *mut c_void {
    if ptr.is_null() {
        return std::ptr::null_mut();
    }
    let arc = Arc::from_raw(ptr as *const i64);
    let cloned = Arc::clone(&arc);
    std::mem::forget(arc); // Keep original reference alive
    Arc::into_raw(cloned) as *mut c_void
}

/// Clone an Arc<f32> (increment reference count)
///
/// # Safety
///
/// `ptr` must be null or a live pointer returned by `rust_arc_new_f32` or
/// `rust_arc_clone_f32` whose reference has not been dropped. The returned
/// pointer is a new reference and must be dropped on its own.
#[no_mangle]
pub unsafe extern "C" fn rust_arc_clone_f32(ptr: *mut c_void) -> *mut c_void {
    if ptr.is_null() {
        return std::ptr::null_mut();
    }
    let arc = Arc::from_raw(ptr as *const f32);
    let cloned = Arc::clone(&arc);
    std::mem::forget(arc);
    Arc::into_raw(cloned) as *mut c_void
}

/// Clone an Arc<f64> (increment reference count)
///
/// # Safety
///
/// `ptr` must be null or a live pointer returned by `rust_arc_new_f64` or
/// `rust_arc_clone_f64` whose reference has not been dropped. The returned
/// pointer is a new reference and must be dropped on its own.
#[no_mangle]
pub unsafe extern "C" fn rust_arc_clone_f64(ptr: *mut c_void) -> *mut c_void {
    if ptr.is_null() {
        return std::ptr::null_mut();
    }
    let arc = Arc::from_raw(ptr as *const f64);
    let cloned = Arc::clone(&arc);
    std::mem::forget(arc); // Keep original reference alive
    Arc::into_raw(cloned) as *mut c_void
}

/// Drop an Arc<i32> (decrement reference count)
///
/// # Safety
///
/// `ptr` must be null or a live pointer returned by `rust_arc_new_i32` or
/// `rust_arc_clone_i32`, dropped at most once; it is invalid afterwards.
#[no_mangle]
pub unsafe extern "C" fn rust_arc_drop_i32(ptr: *mut c_void) {
    if !ptr.is_null() {
        let _ = Arc::from_raw(ptr as *const i32);
    }
}

/// Drop an Arc<i64> (decrement reference count)
///
/// # Safety
///
/// `ptr` must be null or a live pointer returned by `rust_arc_new_i64` or
/// `rust_arc_clone_i64`, dropped at most once; it is invalid afterwards.
#[no_mangle]
pub unsafe extern "C" fn rust_arc_drop_i64(ptr: *mut c_void) {
    if !ptr.is_null() {
        let _ = Arc::from_raw(ptr as *const i64);
    }
}

/// Drop an Arc<f32> (decrement reference count)
///
/// # Safety
///
/// `ptr` must be null or a live pointer returned by `rust_arc_new_f32` or
/// `rust_arc_clone_f32`, dropped at most once; it is invalid afterwards.
#[no_mangle]
pub unsafe extern "C" fn rust_arc_drop_f32(ptr: *mut c_void) {
    if !ptr.is_null() {
        let _ = Arc::from_raw(ptr as *const f32);
    }
}

/// Drop an Arc<f64> (decrement reference count)
///
/// # Safety
///
/// `ptr` must be null or a live pointer returned by `rust_arc_new_f64` or
/// `rust_arc_clone_f64`, dropped at most once; it is invalid afterwards.
#[no_mangle]
pub unsafe extern "C" fn rust_arc_drop_f64(ptr: *mut c_void) {
    if !ptr.is_null() {
        let _ = Arc::from_raw(ptr as *const f64);
    }
}

// ============================================================================
// Vec<T> helpers
// ============================================================================

/// C-compatible representation of Vec<T>
#[repr(C)]
pub struct CVec {
    ptr: *mut c_void,
    len: usize,
    cap: usize,
}

impl CVec {
    // Keep the non-null, aligned pointer Rust uses even at zero capacity.
    // Julia uses a null pointer to recognize a dropped RustVec.
    fn from_vec<T>(vec: Vec<T>) -> Self {
        let mut vec = std::mem::ManuallyDrop::new(vec);
        Self {
            ptr: vec.as_mut_ptr().cast(),
            len: vec.len(),
            cap: vec.capacity(),
        }
    }

    // For a non-empty, non-null input the caller supplies a readable slice.
    unsafe fn copy_from_array<T: Copy>(data: *const T, len: usize) -> Self {
        if len == 0 {
            return Self::from_vec(Vec::<T>::new());
        }
        if data.is_null() {
            return Self {
                ptr: std::ptr::null_mut(),
                len: 0,
                cap: 0,
            };
        }
        let slice = unsafe { std::slice::from_raw_parts(data, len) };
        Self::from_vec(slice.to_vec())
    }

    // Only the matching typed entry point may consume the vector's raw parts.
    unsafe fn push<T>(self, value: T) -> Self {
        let mut vec = if self.ptr.is_null() {
            Vec::new()
        } else {
            unsafe { Vec::from_raw_parts(self.ptr.cast::<T>(), self.len, self.cap) }
        };
        vec.push(value);
        Self::from_vec(vec)
    }
}

/// Create an empty `Vec<i32>`.
#[no_mangle]
pub extern "C" fn rust_vec_new_i32() -> CVec {
    CVec::from_vec(Vec::<i32>::new())
}

/// Drop a Vec<i32>
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<i32>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
/// It is freed here and must not be used afterwards.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_drop_i32(vec: CVec) {
    if !vec.ptr.is_null() && vec.cap > 0 {
        let _ = Vec::from_raw_parts(vec.ptr as *mut i32, vec.len, vec.cap);
    }
}

/// Drop a Vec<i64>
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<i64>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
/// It is freed here and must not be used afterwards.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_drop_i64(vec: CVec) {
    if !vec.ptr.is_null() && vec.cap > 0 {
        let _ = Vec::from_raw_parts(vec.ptr as *mut i64, vec.len, vec.cap);
    }
}

/// Drop a Vec<f32>
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<f32>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
/// It is freed here and must not be used afterwards.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_drop_f32(vec: CVec) {
    if !vec.ptr.is_null() && vec.cap > 0 {
        let _ = Vec::from_raw_parts(vec.ptr as *mut f32, vec.len, vec.cap);
    }
}

/// Drop a Vec<f64>
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<f64>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
/// It is freed here and must not be used afterwards.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_drop_f64(vec: CVec) {
    if !vec.ptr.is_null() && vec.cap > 0 {
        let _ = Vec::from_raw_parts(vec.ptr as *mut f64, vec.len, vec.cap);
    }
}

/// Copy a C array into a `Vec<i32>`. An empty input needs no storage.
///
/// # Safety
///
/// For a nonzero `len` a non-null `data` must describe a readable slice of
/// `len` elements. Null with a nonzero length returns a null descriptor.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_new_from_array_i32(data: *const i32, len: usize) -> CVec {
    unsafe { CVec::copy_from_array(data, len) }
}

/// Copy a C array into a `Vec<i64>`. An empty input needs no storage.
///
/// # Safety
///
/// For a nonzero `len` a non-null `data` must describe a readable slice of
/// `len` elements. Null with a nonzero length returns a null descriptor.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_new_from_array_i64(data: *const i64, len: usize) -> CVec {
    unsafe { CVec::copy_from_array(data, len) }
}

/// Copy a C array into a `Vec<f32>`. An empty input needs no storage.
///
/// # Safety
///
/// For a nonzero `len` a non-null `data` must describe a readable slice of
/// `len` elements. Null with a nonzero length returns a null descriptor.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_new_from_array_f32(data: *const f32, len: usize) -> CVec {
    unsafe { CVec::copy_from_array(data, len) }
}

/// Copy a C array into a `Vec<f64>`. An empty input needs no storage.
///
/// # Safety
///
/// For a nonzero `len` a non-null `data` must describe a readable slice of
/// `len` elements. Null with a nonzero length returns a null descriptor.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_new_from_array_f64(data: *const f64, len: usize) -> CVec {
    unsafe { CVec::copy_from_array(data, len) }
}

// ============================================================================
// Vec<T> element access
// ============================================================================

/// Get an element from Vec<i32> by index
/// Returns 0 if index is out of bounds (caller should check bounds first)
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<i32>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_get_i32(vec: CVec, index: usize) -> i32 {
    if vec.ptr.is_null() || index >= vec.len {
        return 0;
    }
    let slice = std::slice::from_raw_parts(vec.ptr as *const i32, vec.len);
    slice[index]
}

/// Get an element from Vec<i64> by index
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<i64>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_get_i64(vec: CVec, index: usize) -> i64 {
    if vec.ptr.is_null() || index >= vec.len {
        return 0;
    }
    let slice = std::slice::from_raw_parts(vec.ptr as *const i64, vec.len);
    slice[index]
}

/// Get an element from Vec<f32> by index
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<f32>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_get_f32(vec: CVec, index: usize) -> f32 {
    if vec.ptr.is_null() || index >= vec.len {
        return 0.0;
    }
    let slice = std::slice::from_raw_parts(vec.ptr as *const f32, vec.len);
    slice[index]
}

/// Get an element from Vec<f64> by index
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<f64>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_get_f64(vec: CVec, index: usize) -> f64 {
    if vec.ptr.is_null() || index >= vec.len {
        return 0.0;
    }
    let slice = std::slice::from_raw_parts(vec.ptr as *const f64, vec.len);
    slice[index]
}

/// Set an element in Vec<i32> by index
/// Returns true if successful, false if index is out of bounds
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<i32>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
/// No other reference to the vector's elements may be live during the call.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_set_i32(vec: CVec, index: usize, value: i32) -> bool {
    if vec.ptr.is_null() || index >= vec.len {
        return false;
    }
    let slice = std::slice::from_raw_parts_mut(vec.ptr as *mut i32, vec.len);
    slice[index] = value;
    true
}

/// Set an element in Vec<i64> by index
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<i64>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
/// No other reference to the vector's elements may be live during the call.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_set_i64(vec: CVec, index: usize, value: i64) -> bool {
    if vec.ptr.is_null() || index >= vec.len {
        return false;
    }
    let slice = std::slice::from_raw_parts_mut(vec.ptr as *mut i64, vec.len);
    slice[index] = value;
    true
}

/// Set an element in Vec<f32> by index
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<f32>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
/// No other reference to the vector's elements may be live during the call.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_set_f32(vec: CVec, index: usize, value: f32) -> bool {
    if vec.ptr.is_null() || index >= vec.len {
        return false;
    }
    let slice = std::slice::from_raw_parts_mut(vec.ptr as *mut f32, vec.len);
    slice[index] = value;
    true
}

/// Set an element in Vec<f64> by index
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<f64>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
/// No other reference to the vector's elements may be live during the call.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_set_f64(vec: CVec, index: usize, value: f64) -> bool {
    if vec.ptr.is_null() || index >= vec.len {
        return false;
    }
    let slice = std::slice::from_raw_parts_mut(vec.ptr as *mut f64, vec.len);
    slice[index] = value;
    true
}

// ============================================================================
// Vec<T> copy to C array
// ============================================================================

/// Copy Vec<i32> contents to a C array
/// Returns the number of elements copied
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<i32>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
/// `dest` must be null or valid for writes of `dest_len` `i32` values that
/// do not overlap the vector's buffer.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_copy_to_array_i32(
    vec: CVec,
    dest: *mut i32,
    dest_len: usize,
) -> usize {
    if vec.ptr.is_null() || dest.is_null() {
        return 0;
    }
    let copy_len = std::cmp::min(vec.len, dest_len);
    let src_slice = std::slice::from_raw_parts(vec.ptr as *const i32, copy_len);
    let dest_slice = std::slice::from_raw_parts_mut(dest, copy_len);
    dest_slice.copy_from_slice(src_slice);
    copy_len
}

/// Copy Vec<i64> contents to a C array
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<i64>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
/// `dest` must be null or valid for writes of `dest_len` `i64` values that
/// do not overlap the vector's buffer.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_copy_to_array_i64(
    vec: CVec,
    dest: *mut i64,
    dest_len: usize,
) -> usize {
    if vec.ptr.is_null() || dest.is_null() {
        return 0;
    }
    let copy_len = std::cmp::min(vec.len, dest_len);
    let src_slice = std::slice::from_raw_parts(vec.ptr as *const i64, copy_len);
    let dest_slice = std::slice::from_raw_parts_mut(dest, copy_len);
    dest_slice.copy_from_slice(src_slice);
    copy_len
}

/// Copy Vec<f32> contents to a C array
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<f32>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
/// `dest` must be null or valid for writes of `dest_len` `f32` values that
/// do not overlap the vector's buffer.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_copy_to_array_f32(
    vec: CVec,
    dest: *mut f32,
    dest_len: usize,
) -> usize {
    if vec.ptr.is_null() || dest.is_null() {
        return 0;
    }
    let copy_len = std::cmp::min(vec.len, dest_len);
    let src_slice = std::slice::from_raw_parts(vec.ptr as *const f32, copy_len);
    let dest_slice = std::slice::from_raw_parts_mut(dest, copy_len);
    dest_slice.copy_from_slice(src_slice);
    copy_len
}

/// Copy Vec<f64> contents to a C array
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<f64>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
/// `dest` must be null or valid for writes of `dest_len` `f64` values that
/// do not overlap the vector's buffer.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_copy_to_array_f64(
    vec: CVec,
    dest: *mut f64,
    dest_len: usize,
) -> usize {
    if vec.ptr.is_null() || dest.is_null() {
        return 0;
    }
    let copy_len = std::cmp::min(vec.len, dest_len);
    let src_slice = std::slice::from_raw_parts(vec.ptr as *const f64, copy_len);
    let dest_slice = std::slice::from_raw_parts_mut(dest, copy_len);
    dest_slice.copy_from_slice(src_slice);
    copy_len
}

// ============================================================================
// Vec<T> push operations
// ============================================================================

/// Push a value to Vec<i32>
/// Returns a new CVec (the original vec is consumed)
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<i32>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
/// `vec` is consumed: only the returned `CVec` may be used afterwards.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_push_i32(vec: CVec, value: i32) -> CVec {
    unsafe { vec.push(value) }
}

/// Push a value to Vec<i64>
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<i64>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
/// `vec` is consumed: only the returned `CVec` may be used afterwards.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_push_i64(vec: CVec, value: i64) -> CVec {
    unsafe { vec.push(value) }
}

/// Push a value to Vec<f32>
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<f32>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
/// `vec` is consumed: only the returned `CVec` may be used afterwards.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_push_f32(vec: CVec, value: f32) -> CVec {
    unsafe { vec.push(value) }
}

/// Push a value to Vec<f64>
///
/// # Safety
///
/// `vec` must have a null `ptr`, or describe a live `Vec<f64>` created by this
/// library (`ptr`, `len` and `cap` exactly as returned) and not yet dropped.
/// `vec` is consumed: only the returned `CVec` may be used afterwards.
#[no_mangle]
pub unsafe extern "C" fn rust_vec_push_f64(vec: CVec, value: f64) -> CVec {
    unsafe { vec.push(value) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_array_can_be_dropped_without_growing_it() {
        // A zero-length input requires no storage on the caller's side.
        unsafe {
            let v = rust_vec_new_from_array_f64(std::ptr::null(), 0);
            assert!(!v.ptr.is_null());
            assert!(v.ptr.cast::<f64>().is_aligned());
            assert_eq!((v.len, v.cap), (0, 0));
            rust_vec_drop_f64(v);
        }
    }

    #[test]
    fn empty_array_grows_like_a_new_vec() {
        let input: [i32; 0] = [];
        unsafe {
            for v in [
                rust_vec_new_i32(),
                rust_vec_new_from_array_i32(input.as_ptr(), input.len()),
            ] {
                assert!(!v.ptr.is_null());
                assert_eq!((v.len, v.cap), (0, 0));
                let v = rust_vec_push_i32(v, 42);
                assert_eq!(v.len, 1);
                assert_eq!(*v.ptr.cast::<i32>(), 42);
                rust_vec_drop_i32(v);
            }
        }
    }
}
