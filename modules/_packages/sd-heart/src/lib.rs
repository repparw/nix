// SPDX-License-Identifier: GPL-3.0-or-later
use espeak_ng::Translator;
use std::ffi::{c_char, CStr, CString};
use std::path::Path;

// Use the same translator and base language as Fono's KokoroVoice.
fn phonemize(data: &str, text: &str) -> Option<CString> {
    let translator = Translator::new("en", Some(Path::new(data))).ok()?;
    let text = text
        .replace('Ș', "Ş")
        .replace('ș', "ş")
        .replace('Ț', "Ţ")
        .replace('ț', "ţ");
    CString::new(translator.text_to_ipa(&text).ok()?).ok()
}

/// # Safety
/// Both arguments must be valid NUL-terminated strings.
#[no_mangle]
pub unsafe extern "C" fn heart_ipa(data: *const c_char, text: *const c_char) -> *mut c_char {
    std::panic::catch_unwind(|| {
        let data = CStr::from_ptr(data).to_str().ok()?;
        let text = CStr::from_ptr(text).to_str().ok()?;
        phonemize(data, text)
    })
    .ok()
    .flatten()
    .map_or(std::ptr::null_mut(), CString::into_raw)
}

/// # Safety
/// Pass a non-null result from heart_ipa exactly once.
#[no_mangle]
pub unsafe extern "C" fn heart_ipa_free(ipa: *mut c_char) {
    drop(CString::from_raw(ipa));
}
