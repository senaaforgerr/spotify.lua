//! HTTP client implemented with `java.net.HttpURLConnection` through JNI.

use crate::buffer::BoundedBuffer;
use crate::jni::{checked, take_exception, with_local_frame};
use ::jni::objects::{GlobalRef, JObject, JValue};
use ::jni::JNIEnv;

const CONNECT_TIMEOUT_MS: i32 = 10_000;
const READ_TIMEOUT_MS: i32 = 30_000;
const STREAM_CHUNK: usize = 8192;
const LOCAL_FRAME_SLOTS: i32 = 48;
const DEFAULT_AGENT: &str = "Mozilla/5.0 (Linux; Android 13) sena-spotify/1.0";

pub struct HttpResponse {
    pub status: i32,
    pub body: Vec<u8>,
}

pub struct HttpClient {
    url_class: GlobalRef,
}

impl HttpClient {
    pub fn new(env: &mut JNIEnv<'_>) -> Result<Self, String> {
        let url_class = global_class(env, "java/net/URL")?;
        // Fail early if the runtime does not expose the classes the client
        // depends on, instead of failing on the first request.
        for name in [
            "java/net/HttpURLConnection",
            "java/io/InputStream",
            "java/io/OutputStream",
        ] {
            let class = env.find_class(name);
            let _ = checked(env, name, class)?;
        }
        Ok(Self { url_class })
    }

    pub fn request(
        &self,
        env: &mut JNIEnv<'_>,
        method: &str,
        url: &str,
        headers: &str,
        body: &[u8],
    ) -> Result<HttpResponse, String> {
        with_local_frame(env, LOCAL_FRAME_SLOTS, |env| {
            self.request_inner(env, method, url, headers, body)
        })
    }

    fn request_inner(
        &self,
        env: &mut JNIEnv<'_>,
        method: &str,
        url: &str,
        headers: &str,
        body: &[u8],
    ) -> Result<HttpResponse, String> {
        let connection = self.open_connection(env, url, headers)?;
        let result = self.send(env, &connection, method, body);
        let disconnect = env.call_method(&connection, "disconnect", "()V", &[]);
        if disconnect.is_err() {
            let _ = env.exception_clear();
        }
        result
    }

    fn open_connection<'local>(
        &self,
        env: &mut JNIEnv<'local>,
        url: &str,
        headers: &str,
    ) -> Result<JObject<'local>, String> {
        let url_text = env.new_string(url);
        let url_text = checked(env, "url string", url_text)?;

        let url_object = env.new_object(
            &self.url_class,
            "(Ljava/lang/String;)V",
            &[JValue::Object(&url_text)],
        );
        let _ = env.delete_local_ref(url_text);
        let url_object = checked(env, "new URL", url_object)?;

        let value = env.call_method(
            &url_object,
            "openConnection",
            "()Ljava/net/URLConnection;",
            &[],
        );
        let _ = env.delete_local_ref(url_object);
        let value = checked(env, "openConnection", value)?;
        let connection = checked(env, "openConnection", value.l())?;
        if connection.is_null() {
            return Err("openConnection: null connection".to_owned());
        }

        if let Err(error) = self.configure_connection(env, &connection, headers) {
            let _ = env.call_method(&connection, "disconnect", "()V", &[]);
            let _ = env.exception_clear();
            return Err(error);
        }
        Ok(connection)
    }

    fn configure_connection(
        &self,
        env: &mut JNIEnv<'_>,
        connection: &JObject<'_>,
        headers: &str,
    ) -> Result<(), String> {
        let result = env.call_method(
            connection,
            "setConnectTimeout",
            "(I)V",
            &[JValue::Int(CONNECT_TIMEOUT_MS)],
        );
        checked(env, "setConnectTimeout", result)?;
        let result = env.call_method(
            connection,
            "setReadTimeout",
            "(I)V",
            &[JValue::Int(READ_TIMEOUT_MS)],
        );
        checked(env, "setReadTimeout", result)?;
        let result = env.call_method(
            connection,
            "setInstanceFollowRedirects",
            "(Z)V",
            &[JValue::Bool(1)],
        );
        checked(env, "setInstanceFollowRedirects", result)?;

        let parsed = parse_headers(headers);
        let has_agent = has_user_agent(&parsed);
        for (key, value) in &parsed {
            self.set_property(env, connection, key, value)?;
        }
        if !has_agent {
            self.set_property(env, connection, "User-Agent", DEFAULT_AGENT)?;
        }
        self.set_property(env, connection, "Accept-Encoding", "identity")?;
        Ok(())
    }

    fn set_property(
        &self,
        env: &mut JNIEnv<'_>,
        connection: &JObject<'_>,
        key: &str,
        value: &str,
    ) -> Result<(), String> {
        let key_text = env.new_string(key);
        let key_text = checked(env, "header string", key_text)?;
        let value_text = env.new_string(value);
        let value_text = checked(env, "header string", value_text)?;

        let result = env.call_method(
            connection,
            "setRequestProperty",
            "(Ljava/lang/String;Ljava/lang/String;)V",
            &[JValue::Object(&key_text), JValue::Object(&value_text)],
        );
        let _ = env.delete_local_ref(key_text);
        let _ = env.delete_local_ref(value_text);
        checked(env, key, result)?;
        Ok(())
    }

    fn send(
        &self,
        env: &mut JNIEnv<'_>,
        connection: &JObject<'_>,
        method: &str,
        body: &[u8],
    ) -> Result<HttpResponse, String> {
        let verb = if method.is_empty() { "GET" } else { method };
        let method_text = env.new_string(verb);
        let method_text = checked(env, "method string", method_text)?;
        let result = env.call_method(
            connection,
            "setRequestMethod",
            "(Ljava/lang/String;)V",
            &[JValue::Object(&method_text)],
        );
        let _ = env.delete_local_ref(method_text);
        checked(env, "setRequestMethod", result)?;

        let send_body = !body.is_empty()
            || verb.eq_ignore_ascii_case("POST")
            || verb.eq_ignore_ascii_case("PUT")
            || verb.eq_ignore_ascii_case("PATCH");
        if send_body {
            let result = env.call_method(connection, "setDoOutput", "(Z)V", &[JValue::Bool(1)]);
            checked(env, "setDoOutput", result)?;
            let result = env.call_method(
                connection,
                "setFixedLengthStreamingMode",
                "(I)V",
                &[JValue::Int(body.len() as i32)],
            );
            checked(env, "setFixedLengthStreamingMode", result)?;

            let output = env.call_method(
                connection,
                "getOutputStream",
                "()Ljava/io/OutputStream;",
                &[],
            );
            let output = checked(env, "getOutputStream", output)?;
            let output = checked(env, "getOutputStream", output.l())?;

            let write_result = write_body(env, &output, body);
            let close_result = env.call_method(&output, "close", "()V", &[]);
            if close_result.is_err() {
                let _ = env.exception_clear();
            }
            write_result?;
            checked(env, "close output", close_result)?;
        }

        self.read_response(env, connection)
    }

    fn read_response(
        &self,
        env: &mut JNIEnv<'_>,
        connection: &JObject<'_>,
    ) -> Result<HttpResponse, String> {
        let value = env.call_method(connection, "getResponseCode", "()I", &[]);
        let value = checked(env, "getResponseCode", value)?;
        let status = checked(env, "getResponseCode", value.i())?;
        let success = (200..300).contains(&status);

        let value = env.call_method(
            connection,
            if success {
                "getInputStream"
            } else {
                "getErrorStream"
            },
            "()Ljava/io/InputStream;",
            &[],
        );
        let value = match value {
            Ok(value) => value,
            Err(error) => {
                if success {
                    return Err(match take_exception(env, "getInputStream") {
                        Some(message) => message,
                        None => format!("getInputStream: {error}"),
                    });
                }
                let _ = env.exception_clear();
                return Ok(HttpResponse {
                    status,
                    body: Vec::new(),
                });
            }
        };

        let stream = match value.l() {
            Ok(stream) if !stream.is_null() => stream,
            _ => {
                if success {
                    return Err(take_exception(env, "getInputStream")
                        .unwrap_or_else(|| "getInputStream: null stream".to_owned()));
                }
                let _ = env.exception_clear();
                return Ok(HttpResponse {
                    status,
                    body: Vec::new(),
                });
            }
        };

        let mut response = BoundedBuffer::new();
        let read_result = (|| -> Result<(), String> {
            let chunk = env.new_byte_array(STREAM_CHUNK as i32);
            let chunk = checked(env, "byte array", chunk)?;
            let mut buffer = [0i8; STREAM_CHUNK];
            read_stream(env, &stream, &chunk, &mut buffer, &mut response)
        })();

        // The stream must be closed even when the chunk allocation or a read
        // fails; otherwise the connection keeps the socket until disconnect.
        let close_result = env.call_method(&stream, "close", "()V", &[]);
        if close_result.is_err() {
            let _ = env.exception_clear();
        }
        read_result?;

        Ok(HttpResponse {
            status,
            body: response.into_vec(),
        })
    }
}

fn global_class(env: &mut JNIEnv<'_>, name: &str) -> Result<GlobalRef, String> {
    let class = env.find_class(name);
    let class = checked(env, name, class)?;
    let reference = env.new_global_ref(&class);
    checked(env, name, reference)
}

fn write_body(env: &mut JNIEnv<'_>, output: &JObject<'_>, body: &[u8]) -> Result<(), String> {
    if body.is_empty() {
        return Ok(());
    }

    let chunk = env.new_byte_array(STREAM_CHUNK as i32);
    let chunk = checked(env, "post byte array", chunk)?;
    let mut buffer = [0i8; STREAM_CHUNK];

    for part in body.chunks(STREAM_CHUNK) {
        for (target, &source) in buffer.iter_mut().zip(part) {
            *target = source as i8;
        }
        let result = env.set_byte_array_region(&chunk, 0, &buffer[..part.len()]);
        checked(env, "write bytes", result)?;
        let result = env.call_method(
            output,
            "write",
            "([BII)V",
            &[
                JValue::Object(&chunk),
                JValue::Int(0),
                JValue::Int(part.len() as i32),
            ],
        );
        checked(env, "write", result)?;
    }
    Ok(())
}

fn read_stream(
    env: &mut JNIEnv<'_>,
    stream: &JObject<'_>,
    chunk: &::jni::objects::JByteArray<'_>,
    buffer: &mut [i8; STREAM_CHUNK],
    response: &mut BoundedBuffer,
) -> Result<(), String> {
    loop {
        let value = env.call_method(stream, "read", "([B)I", &[JValue::Object(chunk)]);
        let value = checked(env, "read", value)?;
        let count = checked(env, "read", value.i())?;
        if count < 0 {
            break;
        }
        if count == 0 {
            continue;
        }
        let count = count as usize;
        if count > buffer.len() {
            return Err("read: invalid chunk length".to_owned());
        }

        let result = env.get_byte_array_region(chunk, 0, &mut buffer[..count]);
        checked(env, "read bytes", result)?;

        // jbyte and u8 have the same layout; the slice only lives until append.
        let bytes = unsafe { std::slice::from_raw_parts(buffer.as_ptr().cast::<u8>(), count) };
        if !response.append(bytes) {
            return Err("body too large".to_owned());
        }
    }
    Ok(())
}

/// Parses `Key: Value` lines from the Lua-facing header string.
pub fn parse_headers(headers: &str) -> Vec<(String, String)> {
    let mut parsed = Vec::new();
    for raw in headers.split('\n') {
        let line = raw.strip_suffix('\r').unwrap_or(raw);
        let Some((key, value)) = line.split_once(':') else {
            continue;
        };
        let key = key.trim_matches(|c| c == ' ' || c == '\t');
        let value = value.trim_matches(|c| c == ' ' || c == '\t');
        if key.is_empty() || key.len() >= 96 || value.len() >= 1024 {
            continue;
        }
        parsed.push((key.to_owned(), value.to_owned()));
    }
    parsed
}

pub fn has_user_agent(headers: &[(String, String)]) -> bool {
    headers
        .iter()
        .any(|(key, _)| key.eq_ignore_ascii_case("User-Agent"))
}

#[cfg(test)]
mod tests {
    use super::{has_user_agent, parse_headers};

    #[test]
    fn parses_lines_and_strips_cr() {
        let headers = parse_headers("A: 1\nB: two\r\n\r\n");
        assert_eq!(
            headers,
            vec![
                ("A".to_owned(), "1".to_owned()),
                ("B".to_owned(), "two".to_owned())
            ]
        );
    }

    #[test]
    fn ignores_lines_without_colon() {
        let headers = parse_headers("broken\nC: 3");
        assert_eq!(headers, vec![("C".to_owned(), "3".to_owned())]);
    }

    #[test]
    fn trims_keys_and_values() {
        let headers = parse_headers("  Accept \t:  application/json \t");
        assert_eq!(
            headers,
            vec![("Accept".to_owned(), "application/json".to_owned())]
        );
    }

    #[test]
    fn detects_user_agent_case_insensitively() {
        let headers = parse_headers("user-agent: test");
        assert!(has_user_agent(&headers));
        let headers = parse_headers("Accept: */*");
        assert!(!has_user_agent(&headers));
    }

    #[test]
    fn ignores_oversized_key_or_value() {
        let long_key = "k".repeat(96);
        let long_value = "v".repeat(1024);
        let input = format!("{long_key}: ok\nKey: {long_value}\nGood: yes");
        let headers = parse_headers(&input);
        assert_eq!(headers, vec![("Good".to_owned(), "yes".to_owned())]);
    }

    #[test]
    fn allows_empty_value() {
        let headers = parse_headers("X-Empty:");
        assert_eq!(headers, vec![("X-Empty".to_owned(), String::new())]);
    }
}
