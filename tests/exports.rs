use std::ffi::{c_char, c_void};

#[test]
fn idle_audio_state_is_zero() {
    assert_eq!(spaudio::sp_audio_state(), 0);
    assert_eq!(spaudio::sp_audio_get_position_ms(), 0);
    assert_eq!(spaudio::sp_audio_get_duration_ms(), 0);
}

#[test]
fn audio_error_rejects_null_and_empty_buffers() {
    unsafe {
        assert_eq!(spaudio::sp_audio_error(std::ptr::null_mut(), 0), 0);
        let mut buffer = [0u8; 8];
        assert_eq!(
            spaudio::sp_audio_error(buffer.as_mut_ptr().cast::<c_char>(), 0),
            0
        );
        assert_eq!(
            spaudio::sp_audio_error(buffer.as_mut_ptr().cast::<c_char>(), 8),
            0
        );
    }
}

#[test]
fn unknown_http_ids_report_errors() {
    assert_eq!(spaudio::sp_http_state(-1), -1);
    assert_eq!(spaudio::sp_http_status(-1), -1);
    assert_eq!(spaudio::sp_http_size(-1), -1);
    assert_eq!(spaudio::sp_http_release(-1), -1);
    unsafe {
        let mut buffer = [0u8; 8];
        assert_eq!(
            spaudio::sp_http_read(-1, buffer.as_mut_ptr().cast::<c_void>(), 8),
            -1
        );
        assert_eq!(
            spaudio::sp_http_error(-1, buffer.as_mut_ptr().cast::<c_char>(), 8),
            0
        );
    }
}

#[test]
fn invalid_http_arguments_are_rejected() {
    unsafe {
        assert_eq!(
            spaudio::sp_http_request(
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
                0
            ),
            -1
        );

        let url = c"https://example.com".as_ptr();
        assert_eq!(
            spaudio::sp_http_request(c"GET".as_ptr(), url, std::ptr::null(), std::ptr::null(), -1),
            -1
        );
        assert_eq!(
            spaudio::sp_http_request(c"POST".as_ptr(), url, std::ptr::null(), std::ptr::null(), 1),
            -1
        );
        assert_eq!(
            spaudio::sp_http_request(
                c"POST".as_ptr(),
                url,
                std::ptr::null(),
                std::ptr::null(),
                (spaudio::http_queue::MAX_POST + 1) as i32
            ),
            -1
        );
    }
}

#[test]
fn missing_java_vm_is_reported() {
    unsafe {
        let url = c"https://example.com".as_ptr();
        assert_eq!(
            spaudio::sp_http_request(c"GET".as_ptr(), url, std::ptr::null(), std::ptr::null(), 0),
            -3
        );
        assert_eq!(spaudio::sp_http_get(url, std::ptr::null()), -3);
    }
}

#[test]
fn empty_audio_url_is_rejected() {
    unsafe {
        assert_eq!(spaudio::sp_audio_play(std::ptr::null()), -1);
        assert_eq!(spaudio::sp_audio_play(c"".as_ptr()), -1);
    }
}

#[test]
fn shutdown_is_idempotent() {
    spaudio::sp_http_shutdown();
    spaudio::sp_http_shutdown();
    assert_eq!(spaudio::sp_http_state(-1), -1);
}
