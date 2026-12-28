use mpx_client::fixture::{Access, Scope, Session};
use std::process::ExitCode;

fn fail(code: u8, reason: &str) -> ExitCode {
    eprintln!(r#"{{"schema":1,"ok":false,"error":"{reason}"}}"#);
    ExitCode::from(code)
}

fn discover() {
    let play = cfg!(all(any(target_os = "macos", windows), feature = "renderer"));
    println!(
        r#"{{"schema":1,"version":"{}","commands":[{{"argv":["discover"],"effect":"read"}},{{"argv":["snapshot","--fixture"],"effect":"read"}}{}],"network":false}}"#,
        env!("CARGO_PKG_VERSION"),
        if play {
            r#",{"argv":["play","--local","<path>"],"effect":"output","optional":["--diagnostics"],"formats":["pcm-wave-16","pcm-wave-24"]}"#
        } else {
            ""
        }
    );
}

fn snapshot() {
    let mut libraries = Vec::new();
    for server in [1, 2] {
        let session = Session::paused(Scope {
            server,
            library: 1,
            session: 2,
        });
        let mut viewer = session.pair(Access::Observe);
        let state = viewer.connect(1).expect("fixed compatible fixture").state();
        let scope = viewer.scope();
        libraries.push(format!(r#"{{"server":{},"library":{},"name":"Trial","session":{},"rev":{},"track":"track-a","queue":["track-a","track-a"],"occurrence":{},"playing":{},"position_ms":{},"position_seq":{}}}"#,
            scope.server,scope.library,scope.session,state.rev,state.occurrence,state.playing,state.position_ms,state.position_seq));
    }
    println!(
        r#"{{"schema":1,"source":"fixture","libraries":[{}]}}"#,
        libraries.join(",")
    );
}

fn main() -> ExitCode {
    let mut args = std::env::args_os().skip(1);
    match (args.next(), args.next(), args.next(), args.next()) {
        (None, None, None, None) => discover(),
        (Some(op), None, None, None) if op == "discover" || op == "--help" => discover(),
        (Some(op), Some(mode), None, None) if op == "snapshot" && mode == "--fixture" => snapshot(),
        #[cfg(all(any(target_os = "macos", windows), feature = "renderer"))]
        (Some(op), Some(mode), Some(path), Some(flag))
            if op == "play"
                && mode == "--local"
                && !path.is_empty()
                && flag == "--diagnostics"
                && args.next().is_none() =>
        {
            use std::io::Write;
            let (result, report) = mpx_client::renderer::diagnose(std::path::Path::new(&path));
            // Only the explicit diagnostic mode changes the output format.
            if std::io::stdout()
                .lock()
                .write_all(report.as_bytes())
                .is_err()
            {
                return fail(5, "report_unavailable");
            }
            if result.is_err() {
                return ExitCode::from(4);
            }
        }
        (Some(op), Some(mode), Some(path), None)
            if op == "play" && mode == "--local" && !path.is_empty() =>
        {
            #[cfg(all(any(target_os = "macos", windows), feature = "renderer"))]
            match mpx_client::renderer::play(std::path::Path::new(&path)) {
                Ok(frames) => println!(
                    r#"{{"schema":1,"ok":true,"source":"local","drained_frames":{frames}}}"#
                ),
                Err(e) => {
                    return fail(
                        4,
                        match e.kind() {
                            std::io::ErrorKind::NotFound => "missing",
                            std::io::ErrorKind::InvalidData | std::io::ErrorKind::UnexpectedEof => {
                                "invalid_wave"
                            }
                            _ => "playback_failed",
                        },
                    );
                }
            }
            #[cfg(not(all(any(target_os = "macos", windows), feature = "renderer")))]
            return fail(3, "output_unavailable");
        }
        _ => return fail(2, "invalid_arguments"),
    }
    ExitCode::SUCCESS
}
