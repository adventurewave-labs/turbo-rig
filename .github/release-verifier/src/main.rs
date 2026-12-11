use sha2::{Digest, Sha256};
use std::{
    env,
    io::{self, Read},
    process::ExitCode,
};

const MATCH: u8 = 0;
const MISMATCH: u8 = 1;
const INPUT_ERROR: u8 = 2;

fn sha256(mut input: impl Read) -> io::Result<String> {
    let mut hasher = Sha256::new();
    let mut buffer = [0; 64 * 1024];
    loop {
        match input.read(&mut buffer) {
            Ok(0) => return Ok(format!("{:x}", hasher.finalize())),
            Ok(count) => hasher.update(&buffer[..count]),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        }
    }
}

fn input_error(reason: &str) -> ExitCode {
    println!(r#"{{"schema":"rig.release-verifier/v1","status":"input_error","reason":"{reason}"}}"#);
    INPUT_ERROR.into()
}

fn main() -> ExitCode {
    let mut args = env::args_os().skip(1);
    let Some(expected) = args.next().and_then(|arg| arg.into_string().ok()) else {
        return input_error("invalid_expected_sha256");
    };
    if args.next().is_some()
        || expected.len() != 64
        || !expected.bytes().all(|b| b.is_ascii_hexdigit())
    {
        return input_error("invalid_expected_sha256");
    }
    let expected = expected.to_ascii_lowercase();
    let Ok(actual) = sha256(io::stdin().lock()) else {
        return input_error("artifact_read_failed");
    };
    let (status, code) = if actual == expected {
        ("match", MATCH)
    } else {
        ("mismatch", MISMATCH)
    };
    println!(
        r#"{{"schema":"rig.release-verifier/v1","status":"{status}","expected_sha256":"{expected}","actual_sha256":"{actual}"}}"#
    );
    code.into()
}
