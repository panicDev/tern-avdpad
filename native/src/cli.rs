//! Command line: `tern-avdpad-bridge serve --port <port> --token <token> [--adb <path>]`.

use std::path::PathBuf;

pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Config {
    pub port: u16,
    pub token: String,
    pub adb: Option<PathBuf>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Command {
    Serve(Config),
    Version,
}

const USAGE: &str =
    "usage: tern-avdpad-bridge serve --port <port, 0 for any> --token <token> [--adb <path>]";

fn valid_token(t: &str) -> bool {
    !t.is_empty()
        && t.len() <= 128
        && t.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

pub fn parse<I: IntoIterator<Item = String>>(args: I) -> Result<Command, String> {
    let mut it = args.into_iter();
    match it.next().as_deref() {
        Some("--version") | Some("-V") | Some("version") => return Ok(Command::Version),
        Some("serve") => {}
        _ => return Err(USAGE.to_string()),
    }
    let mut port = 0u16;
    let mut token = None;
    let mut adb = None;
    while let Some(flag) = it.next() {
        let mut value = |name: &str| {
            it.next()
                .ok_or_else(|| format!("{name} is missing a value\n{USAGE}"))
        };
        match flag.as_str() {
            "--port" => {
                let v = value("--port")?;
                port = v.parse().map_err(|_| format!("Invalid port: {v}"))?;
            }
            "--token" => token = Some(value("--token")?),
            "--adb" => adb = Some(PathBuf::from(value("--adb")?)),
            other => return Err(format!("Unknown option: {other}\n{USAGE}")),
        }
    }
    let token = token.ok_or_else(|| format!("Missing --token\n{USAGE}"))?;
    if !valid_token(&token) {
        return Err("--token may only contain letters, digits, - and _".to_string());
    }
    Ok(Command::Serve(Config { port, token, adb }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(s: &str) -> Vec<String> {
        s.split_whitespace().map(String::from).collect()
    }

    #[test]
    fn parses_serve() {
        let c = parse(args("serve --port 5000 --token abc123 --adb /x/adb")).unwrap();
        assert_eq!(
            c,
            Command::Serve(Config {
                port: 5000,
                token: "abc123".into(),
                adb: Some("/x/adb".into()),
            })
        );
        let Command::Serve(c) = parse(args("serve --token T")).unwrap() else {
            panic!("not serve")
        };
        assert_eq!(c.port, 0);
        assert!(c.adb.is_none());
    }

    #[test]
    fn rejects_bad_input() {
        assert!(parse(args("")).is_err());
        assert!(parse(args("serve")).is_err());
        assert!(parse(args("serve --token")).is_err());
        assert!(parse(args("serve --token a/b")).is_err());
        assert!(parse(args("serve --token a --port x")).is_err());
        assert!(parse(args("serve --token a --port 70000")).is_err());
        assert!(parse(args("serve --token a --bogus 1")).is_err());
        assert_eq!(parse(args("--version")).unwrap(), Command::Version);
    }
}
