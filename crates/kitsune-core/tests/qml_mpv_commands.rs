//! Guards the mpv commands written in QML, which no compiler checks.

use std::path::Path;

/// mpv 0.38 made the third `loadfile` argument a playlist index, so options
/// passed there get the whole command rejected and the player stays stopped.
#[test]
fn loadfile_takes_no_inline_options() {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../kitsune-qt/qml");
    let mut checked = 0;
    for entry in std::fs::read_dir(dir).expect("QML directory") {
        let path = entry.expect("directory entry").path();
        if path.extension().is_none_or(|ext| ext != "qml") {
            continue;
        }
        let source = std::fs::read_to_string(&path).expect("readable QML");
        for call in source.split("[\"loadfile\"").skip(1) {
            let args = call.split(']').next().unwrap_or_default();
            assert!(
                !args.contains('='),
                "{}: loadfile with inline options: [\"loadfile\"{args}]",
                path.display()
            );
            checked += 1;
        }
    }
    assert!(checked > 0, "found no loadfile calls to check");
}
