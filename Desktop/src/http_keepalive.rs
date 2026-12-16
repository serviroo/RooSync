use std::io::Read;

use crate::syncconfig::{RestOutcome, RestStatusError};

pub(crate) enum KeepAliveErr {
    WriteFailed,
    StaleBeforeResponse,
    Other(String),
}

pub(crate) fn read_keepalive_http<R: Read>(reader: &mut R, method: &str) -> Result<(RestOutcome, bool), KeepAliveErr> {
    const MAX_HEADER: usize = 64 << 10;
    const MAX_BODY: usize = 8 << 20;
    const MAX_INTERIM: usize = 8;
    let mut raw = Vec::with_capacity(4096);
    let mut buf = [0u8; 8192];
    let mut interim_count = 0usize;

    let (status_code, status_line, content_length, chunked, server_close, mut extra) = loop {
        let header_end = loop {
            if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                let end = pos + 4;
                if end > MAX_HEADER {
                    return Err(KeepAliveErr::Other("the Syncthing GUI response headers are unreasonably large".into()));
                }
                break end;
            }
            if raw.len() >= MAX_HEADER {
                return Err(KeepAliveErr::Other("the Syncthing GUI response headers are unreasonably large".into()));
            }
            match reader.read(&mut buf) {
                Ok(0) => {
                    if raw.is_empty() && interim_count == 0 {
                        return Err(KeepAliveErr::StaleBeforeResponse);
                    }
                    return Err(KeepAliveErr::Other("the Syncthing GUI closed the connection mid-header".into()));
                }
                Ok(n) => raw.extend_from_slice(&buf[..n]),
                Err(e) if raw.is_empty() && interim_count == 0 => {
                    if matches!(
                        e.kind(),
                        std::io::ErrorKind::UnexpectedEof
                            | std::io::ErrorKind::ConnectionReset
                            | std::io::ErrorKind::BrokenPipe
                    ) {
                        return Err(KeepAliveErr::StaleBeforeResponse);
                    }
                    return Err(KeepAliveErr::Other(format!("could not read the Syncthing GUI response: {}", e)));
                }
                Err(e) => return Err(KeepAliveErr::Other(format!("could not read the Syncthing GUI response: {}", e))),
            }
        };

        let (status_code, status_line, content_length, chunked, server_close) = {
            let head = String::from_utf8_lossy(&raw[..header_end - 4]);
            let line0 = head.lines().next().unwrap_or("").to_string();
            let rest = line0
                .strip_prefix("HTTP/1.1 ")
                .or_else(|| line0.strip_prefix("HTTP/1.0 "))
                .ok_or_else(|| KeepAliveErr::Other("the Syncthing GUI returned a malformed HTTP status line".into()))?;
            let code_str = rest.split_whitespace().next().unwrap_or("");
            if code_str.len() != 3 || !code_str.bytes().all(|b| b.is_ascii_digit()) {
                return Err(KeepAliveErr::Other("the Syncthing GUI returned a malformed HTTP status line".into()));
            }
            let code = code_str
                .parse::<u16>()
                .map_err(|_| KeepAliveErr::Other("the Syncthing GUI returned a malformed HTTP status line".into()))?;
            if !(100..=599).contains(&code) {
                return Err(KeepAliveErr::Other("the Syncthing GUI returned a malformed HTTP status line".into()));
            }
            let mut content_length: Option<usize> = None;
            let mut transfer_encodings: Vec<String> = Vec::new();
            let mut has_transfer_encoding = false;
            let mut close = line0.starts_with("HTTP/1.0");
            for line in head.lines().skip(1) {
                if let Some((name, value)) = line.split_once(':') {
                    let name = name.trim();
                    let value = value.trim();
                    if name.eq_ignore_ascii_case("content-length") {
                        for part in value.split(',') {
                            let part = part.trim();
                            if part.is_empty() || !part.bytes().all(|b| b.is_ascii_digit()) {
                                return Err(KeepAliveErr::Other("invalid Content-Length header from Syncthing GUI".into()));
                            }
                            let n = part
                                .parse::<usize>()
                                .map_err(|_| KeepAliveErr::Other("invalid Content-Length header from Syncthing GUI".into()))?;
                            if let Some(prev) = content_length {
                                if prev != n {
                                    return Err(KeepAliveErr::Other("conflicting Content-Length headers from Syncthing GUI".into()));
                                }
                            } else {
                                content_length = Some(n);
                            }
                        }
                    } else if name.eq_ignore_ascii_case("transfer-encoding") {
                        has_transfer_encoding = true;
                        for token in value.split(',') {
                            let token = token.trim().to_ascii_lowercase();
                            if token.is_empty() {
                                return Err(KeepAliveErr::Other("invalid Transfer-Encoding header from Syncthing GUI".into()));
                            }
                            transfer_encodings.push(token);
                        }
                    } else if name.eq_ignore_ascii_case("connection") {
                        for token in value.split(',') {
                            if token.trim().eq_ignore_ascii_case("close") {
                                close = true;
                            }
                        }
                    }
                }
            }
            if has_transfer_encoding {
                if content_length.is_some() {
                    return Err(KeepAliveErr::Other("ambiguous Transfer-Encoding and Content-Length headers from Syncthing GUI".into()));
                }
                if transfer_encodings.len() != 1 || transfer_encodings[0] != "chunked" {
                    return Err(KeepAliveErr::Other("unsupported Transfer-Encoding header from Syncthing GUI".into()));
                }
            }
            (code, line0, content_length, has_transfer_encoding, close)
        };

        let extra = raw.split_off(header_end);
        if status_code == 101 {
            return Err(KeepAliveErr::Other("the Syncthing GUI returned an unsupported 101 Switching Protocols response".into()));
        }
        if (100..200).contains(&status_code) {
            if content_length.is_some() || chunked {
                return Err(KeepAliveErr::Other("forbidden body framing header on interim response from Syncthing GUI".into()));
            }
            interim_count += 1;
            if interim_count > MAX_INTERIM {
                return Err(KeepAliveErr::Other("too many interim responses from Syncthing GUI".into()));
            }
            raw = extra;
            continue;
        }
        if status_code == 204 && (content_length.is_some() || chunked) {
            return Err(KeepAliveErr::Other("forbidden body framing header on 204 response from Syncthing GUI".into()));
        }
        break (status_code, status_line, content_length, chunked, server_close, extra);
    };

    let (body, reusable) = if method == "HEAD" || status_code == 204 || status_code == 304 {
        (Vec::new(), extra.is_empty() && !server_close)
    } else if chunked {
        let (decoded, clean_eof) = read_chunked_stream(reader, &mut extra, MAX_BODY)?;
        (decoded, clean_eof && !server_close)
    } else if let Some(len) = content_length {
        if len > MAX_BODY {
            return Err(KeepAliveErr::Other("the Syncthing GUI response is unreasonably large".into()));
        }
        let exact = extra.len() <= len;
        if extra.len() > len {
            extra.truncate(len);
        } else if extra.len() < len {
            let need = len - extra.len();
            let old = extra.len();
            extra.resize(len, 0);
            if let Err(e) = reader.read_exact(&mut extra[old..old + need]) {
                return Err(KeepAliveErr::Other(format!("could not read the Syncthing GUI response: {}", e)));
            }
        }
        (extra, exact && !server_close)
    } else {
        loop {
            match reader.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    extra.extend_from_slice(&buf[..n]);
                    if extra.len() > MAX_BODY {
                        return Err(KeepAliveErr::Other("the Syncthing GUI response is unreasonably large".into()));
                    }
                }
                Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => break,
                Err(e) => return Err(KeepAliveErr::Other(format!("could not read the Syncthing GUI response: {}", e))),
            }
        }
        (extra, false)
    };

    let outcome = if !(200..300).contains(&status_code) {
        RestOutcome::Status(RestStatusError {
            status_code,
            status: status_line.trim_start_matches("HTTP/1.1 ").trim_start_matches("HTTP/1.0 ").to_string(),
            body: String::from_utf8_lossy(&body).trim().to_string(),
        })
    } else {
        RestOutcome::Ok(body)
    };
    Ok((outcome, reusable))
}

fn read_chunked_stream<R: Read>(reader: &mut R, buf: &mut Vec<u8>, max_body: usize) -> Result<(Vec<u8>, bool), KeepAliveErr> {
    const MAX_TRAILERS: usize = 16 << 10;
    let mut out = Vec::new();
    let mut pos = 0usize;
    let mut tmp = [0u8; 8192];
    let ensure_line = |reader: &mut R, buf: &mut Vec<u8>, pos: usize, tmp: &mut [u8; 8192]| -> Result<usize, KeepAliveErr> {
        loop {
            if let Some(rel) = buf[pos..].windows(2).position(|w| w == b"\r\n") {
                return Ok(pos + rel);
            }
            if buf.len() - pos > 4096 {
                return Err(KeepAliveErr::Other("invalid chunked header from Syncthing GUI".into()));
            }
            match reader.read(tmp) {
                Ok(0) => return Err(KeepAliveErr::Other("unexpected EOF reading chunked response".into())),
                Ok(n) => buf.extend_from_slice(&tmp[..n]),
                Err(e) => return Err(KeepAliveErr::Other(format!("could not read the Syncthing GUI response: {}", e))),
            }
        }
    };
    loop {
        let line_end = ensure_line(reader, buf, pos, &mut tmp)?;
        let size_line = String::from_utf8_lossy(&buf[pos..line_end]);
        let size_hex = match size_line.split_once(';') {
            Some((prefix, _)) => prefix.trim_end_matches([' ', '\t']),
            None => size_line.as_ref(),
        };
        if size_hex.is_empty() || !size_hex.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(KeepAliveErr::Other("invalid chunk size from Syncthing GUI".into()));
        }
        let size = usize::from_str_radix(size_hex, 16)
            .map_err(|_| KeepAliveErr::Other("invalid chunk size from Syncthing GUI".into()))?;
        pos = line_end + 2;
        if size == 0 {
            let mut trailer_bytes = 0usize;
            loop {
                let trailer_end = ensure_line(reader, buf, pos, &mut tmp)?;
                if trailer_end == pos {
                    let clean = trailer_end + 2 == buf.len();
                    return Ok((out, clean));
                }
                trailer_bytes = trailer_bytes.saturating_add((trailer_end - pos) + 2);
                if trailer_bytes > MAX_TRAILERS {
                    return Err(KeepAliveErr::Other("the Syncthing GUI response trailers are unreasonably large".into()));
                }
                pos = trailer_end + 2;
            }
        }
        if out.len().saturating_add(size) > max_body {
            return Err(KeepAliveErr::Other("the Syncthing GUI response is unreasonably large".into()));
        }
        let needed_end = pos
            .checked_add(size)
            .and_then(|v| v.checked_add(2))
            .ok_or_else(|| KeepAliveErr::Other("the Syncthing GUI response is unreasonably large".into()))?;
        while buf.len() < needed_end {
            match reader.read(&mut tmp) {
                Ok(0) => return Err(KeepAliveErr::Other("unexpected EOF reading chunk data".into())),
                Ok(n) => buf.extend_from_slice(&tmp[..n]),
                Err(e) => return Err(KeepAliveErr::Other(format!("could not read the Syncthing GUI response: {}", e))),
            }
        }
        if &buf[pos + size..needed_end] != b"\r\n" {
            return Err(KeepAliveErr::Other("invalid chunk terminator from Syncthing GUI".into()));
        }
        out.extend_from_slice(&buf[pos..pos + size]);
        pos = needed_end;
        if pos > 65536 {
            buf.drain(..pos);
            pos = 0;
        }
    }
}
