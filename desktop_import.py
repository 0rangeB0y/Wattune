"""Windows file picker for importing Wattune phone journals."""
import argparse
import json
from pathlib import Path
import sys

from import_recording import import_journal, read_journal


def desktop_directory(root):
    """Locate the existing desktop app without requiring sibling folders."""
    settings = root / "wattune-local.json"
    if settings.is_file():
        config = json.loads(settings.read_text(encoding="utf-8"))
        candidate = Path(config["desktop_directory"])
    else:
        candidate = root.parent / "car-dashboard"
    return candidate if (candidate / "Wattune.exe").is_file() or (candidate / "recordings.py").is_file() else None


def main():
    root = Path(sys.executable).resolve().parent if getattr(sys, "frozen", False) else Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", type=Path, help="Validate without importing; prints a summary")
    parser.add_argument("--report", type=Path, help="Write the validation summary to this file (with --check)")
    parser.add_argument("--self-test-ui", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.check:
        data = read_journal(args.check)
        report = json.dumps({k: data[k] for k in ("demo", "complete", "missing", "duplicates", "sha256")} | {"samples": len(data["events"])}, indent=2)
        if args.report:
            args.report.write_text(report, encoding="utf-8")
        elif sys.stdout is not None:
            print(report)
        return
    import tkinter as tk
    from tkinter import filedialog, messagebox
    window = tk.Tk(); window.withdraw()
    try:
        if args.self_test_ui:
            window.update_idletasks()
            if args.report:
                args.report.write_text(json.dumps({"tk_version": window.tk.call("info", "patchlevel"), "file_picker_loaded": bool(filedialog.askopenfilename)}), encoding="utf-8")
            return
        selected = filedialog.askopenfilename(title="Import a Wattune iPhone recording", filetypes=[("Wattune phone recording", "*.wattune"), ("All files", "*.*")])
        if not selected:
            return
        parsed = read_journal(selected)
        if parsed["demo"]:
            destination = root / "demo-imports"
        else:
            desktop = desktop_directory(root)
            if desktop is None:
                selected_desktop = filedialog.askdirectory(title="Choose the folder containing your desktop Wattune app")
                if not selected_desktop:
                    return
                desktop = Path(selected_desktop)
                if not (desktop / "Wattune.exe").is_file() and not (desktop / "recordings.py").is_file():
                    raise ValueError("Select the folder containing Wattune.exe or the desktop source files.")
                (root / "wattune-local.json").write_text(json.dumps({"desktop_directory": str(desktop)}, indent=2), encoding="utf-8")
            destination = desktop / "logs"
        result = import_journal(selected, destination, allow_demo=parsed["demo"])
        text = "This recording was already imported." if result.get("already_imported") else f"Imported {result['observations']:,} readings."
        text += f"\nMissing samples: {parsed['missing']}\nRecording complete: {'yes' if parsed['complete'] else 'no'}"
        text += "\n\nSIMULATION ONLY: saved separately in demo-imports. Your real drive history is unchanged." if parsed["demo"] else "\n\nOpen Wattune > Recordings to see this session."
        messagebox.showinfo("Wattune phone import", text)
    except Exception as error:
        messagebox.showerror("Recording was not imported", str(error))
    finally:
        window.destroy()


if __name__ == "__main__":
    try:
        main()
    except Exception:
        import traceback
        location = Path(sys.executable).resolve().parent if getattr(sys, "frozen", False) else Path(__file__).resolve().parent
        (location / "import-error.txt").write_text(traceback.format_exc(), encoding="utf-8")
        if sys.stderr is not None:
            traceback.print_exc()
        raise SystemExit(1)
