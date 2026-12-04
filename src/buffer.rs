//! Response body buffer with the same 12 MiB limit as the C++ engine.

/// Maximum response body accepted from the network.
pub const MAX_BODY: usize = 12 * 1024 * 1024;

#[derive(Debug, Default)]
pub struct BoundedBuffer {
    data: Vec<u8>,
}

impl BoundedBuffer {
    pub const fn new() -> Self {
        Self { data: Vec::new() }
    }

    /// Appends a chunk. Returns `false` when the body would exceed [`MAX_BODY`]
    /// or when the allocation fails; the buffer is left unchanged on failure.
    pub fn append(&mut self, bytes: &[u8]) -> bool {
        if bytes.is_empty() {
            return true;
        }
        let Some(needed) = self.data.len().checked_add(bytes.len()) else {
            return false;
        };
        if needed > MAX_BODY {
            return false;
        }
        if self.data.try_reserve(bytes.len()).is_err() {
            return false;
        }
        self.data.extend_from_slice(bytes);
        true
    }

    pub fn as_slice(&self) -> &[u8] {
        &self.data
    }

    pub fn len(&self) -> usize {
        self.data.len()
    }

    pub fn is_empty(&self) -> bool {
        self.data.is_empty()
    }

    pub fn into_vec(self) -> Vec<u8> {
        self.data
    }
}

#[cfg(test)]
mod tests {
    use super::{BoundedBuffer, MAX_BODY};

    #[test]
    fn accepts_exactly_the_limit() {
        let mut buffer = BoundedBuffer::new();
        assert!(buffer.append(&vec![0x5a; MAX_BODY]));
        assert_eq!(buffer.len(), MAX_BODY);
        assert!(!buffer.append(&[1]));
        assert_eq!(buffer.len(), MAX_BODY);
    }

    #[test]
    fn zero_length_append_is_a_noop() {
        let mut buffer = BoundedBuffer::new();
        assert!(buffer.append(&[]));
        assert!(buffer.is_empty());
    }

    #[test]
    fn failed_append_keeps_existing_data() {
        let mut buffer = BoundedBuffer::new();
        assert!(buffer.append(b"abc"));
        assert!(!buffer.append(&vec![0; MAX_BODY]));
        assert_eq!(buffer.as_slice(), b"abc");
    }

    #[test]
    fn preserves_chunk_order() {
        let mut buffer = BoundedBuffer::new();
        assert!(buffer.append(b"one"));
        assert!(buffer.append(b"two"));
        assert_eq!(buffer.as_slice(), b"onetwo");
    }
}
