#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use rustyrar_desktop::StartupAction;
use std::path::PathBuf;

fn main() {
    let args: Vec<String> = std::env::args().collect();

    // Support direct Explorer context menu actions inside the desktop GUI with live progress:
    //   rustyrar-desktop.exe extract --here <archive>
    //   rustyrar-desktop.exe extract --to-folder <archive>
    //   rustyrar-desktop.exe create <output.zip> <input...>
    if args.len() >= 3 {
        match args[1].as_str() {
            "extract" => {
                let action = if args[2] == "--here" && args.len() >= 4 {
                    StartupAction::ExtractHere {
                        archive_path: args[3].clone(),
                    }
                } else if args[2] == "--to-folder" && args.len() >= 4 {
                    StartupAction::ExtractToFolder {
                        archive_path: args[3].clone(),
                    }
                } else {
                    StartupAction::ExtractToFolder {
                        archive_path: args[2].clone(),
                    }
                };
                rustyrar_desktop::run_with_action(None, Some(action));
                return;
            }
            "create" if args.len() >= 4 => {
                // Explorer passes selected files separated by spaces when they are
                // not quoted, so merge tokens back into existing paths.
                let mut inputs: Vec<String> = Vec::new();
                let mut i = 3usize;
                while i < args.len() {
                    let mut candidate = args[i].clone();
                    let mut j = i;
                    while !std::path::Path::new(&candidate).exists() && j + 1 < args.len() {
                        j += 1;
                        candidate = format!("{} {}", candidate, args[j]);
                    }
                    if j > i && std::path::Path::new(&candidate).exists() {
                        inputs.push(candidate);
                        i = j + 1;
                    } else {
                        inputs.push(args[i].clone());
                        i += 1;
                    }
                }
                let action = StartupAction::CreateZip {
                    output_path: args[2].clone(),
                    inputs,
                };
                rustyrar_desktop::run_with_action(None, Some(action));
                return;
            }
            _ => {}
        }
    }

    let startup = args
        .get(1)
        .filter(|a| !a.starts_with('-'))
        .map(PathBuf::from)
        .filter(|p| p.exists());

    rustyrar_desktop::run_with_action(startup, None);
}
