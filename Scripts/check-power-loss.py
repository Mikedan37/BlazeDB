#!/usr/bin/env python3
"""What is left of a BlazeDB database after a power loss, on real APFS and HFS+ volumes. macOS only, about two minutes.

    ./Scripts/check-power-loss.py [power losses per volume]

A program makes one confirmed change after the other on a RAM disk. It is frozen, and the raw device is copied: that is
everything the file system gave to the drive so far, without what is only in memory. The database in the copy has to open
with every confirmed change. Exits with 1 when it does not.

Not covered: a drive that loses or reorders what is in its own cache. The ordered sync asks it not to reorder.
"""
import json, os, re, shutil, signal, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORK = os.path.join(ROOT, ".build", "power-loss")
ARM = ["arch", "-arm64"] if subprocess.run(["sysctl", "-n", "hw.optional.arm64"], capture_output=True, text=True).stdout.strip() == "1" else []

PACKAGE = """// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "PowerLoss", platforms: [.macOS(.v15)], dependencies: [.package(name: "BlazeDB", path: "%s")],
    targets: [.executableTarget(name: "PowerLoss", dependencies: [.product(name: "BlazeDB", package: "BlazeDB")], swiftSettings: [.swiftLanguageMode(.v5)])])
""" % ROOT

PROGRAM = """
import BlazeDB
import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
let file = URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("app.blazedb")
let db = try BlazeDBClient(name: "app", fileURL: file, password: "Power-Loss-2026!")
func record(_ n: Int) -> BlazeDataRecord { BlazeDataRecord(["n": .int(n), "text": .string(String(repeating: "x", count: n % 9 == 0 ? 9_000 : 40))]) }
if CommandLine.arguments[1] == "read" {
    print(try db.fetchAll().compactMap { $0.storage["n"]?.intValue }.sorted())
    try db.close()
    exit(0)
}
var ids: [Int: UUID] = [:]
for step in 1... {
    if step % 5 == 3, let id = ids[step - 2] {
        try db.updateFields(id: id, fields: ["n": .int(-step)])
    } else if step % 7 == 5, let id = ids.removeValue(forKey: step - 4) {
        try db.delete(id: id)
    } else {
        ids[step] = try db.insert(record(step))
    }
    print("done", step)
    if step % 130 == 60 { try db.persist() }
    usleep(3_000)
}
"""

def expected(steps):
    """What the database has after so many steps of the program."""
    values = {}
    for step in range(1, steps + 1):
        if step % 5 == 3 and step - 2 in values: values[step - 2] = -step
        elif step % 7 == 5 and step - 4 in values: del values[step - 4]
        else: values[step] = step
    return sorted(values.values())

def run(*command, check=True):
    r = subprocess.run(command, capture_output=True, text=True, errors="replace")
    if check and r.returncode: raise RuntimeError(f"{' '.join(command)}: {r.stderr[-300:]}")
    return r.stdout

def build():
    os.makedirs(os.path.join(WORK, "Sources", "PowerLoss"), exist_ok=True)
    for name, text in (("Package.swift", PACKAGE), ("Sources/PowerLoss/main.swift", PROGRAM)):
        with open(os.path.join(WORK, name), "w") as f: f.write(text)
    r = subprocess.run(ARM + ["swift", "build", "-c", "release"], cwd=WORK, capture_output=True, text=True)
    if r.returncode: sys.exit(r.stdout[-2000:] + r.stderr[-2000:])
    folder = subprocess.run(ARM + ["swift", "build", "-c", "release", "--show-bin-path"], cwd=WORK, capture_output=True, text=True).stdout.strip()
    return os.path.join(folder, "PowerLoss")

def volume(kind, mount):
    device = run("hdiutil", "attach", "-nomount", "ram://131072").split()[0]
    os.makedirs(mount)
    try:
        if kind == "HFS+":
            run("newfs_hfs", "-J", "-v", "power", device)
            run("mount", "-t", "hfs", "-o", "nobrowse", device, mount)
        else:
            made = run("diskutil", "apfs", "createContainer", device)
            container = [d for d in re.findall(r"disk\d+", made) if d != os.path.basename(device)][-1]
            part = re.findall(r"disk\d+s\d+", run("diskutil", "apfs", "addVolume", container, "APFS", "power", "-nomount"))[-1]
            run("mount", "-t", "apfs", "-o", "nobrowse,noowners", "/dev/" + part, mount)
    except Exception:
        run("hdiutil", "detach", "-force", device, check=False)
        raise
    return device

def after_power_loss(program, device, folder):
    """Copies the raw device, and opens the database that is in the copy."""
    image, mounts = os.path.join(folder, "copy.dmg"), os.path.join(folder, "copy")
    run("dd", f"if=/dev/r{os.path.basename(device)}", f"of={image}", "bs=1m")
    os.makedirs(mounts)
    attached = run("hdiutil", "attach", "-nobrowse", "-noautoopen", "-mountroot", mounts, image).split()[0]
    try:
        found = [d for d, _, files in os.walk(mounts) if "app.blazedb" in files]
        if not found: return "the database is not there"
        r = subprocess.run(ARM + [program, "read", found[0]], capture_output=True, text=True)
        lines = [l for l in r.stdout.splitlines() if l.startswith("[")]
        return json.loads(lines[-1]) if r.returncode == 0 and lines else "does not open: " + (re.findall(r"the write-ahead log [^.\"]*", r.stderr) or [r.stderr.strip()[-200:]])[0]
    finally:
        run("hdiutil", "detach", "-force", attached, check=False)
        shutil.rmtree(mounts, ignore_errors=True)
        os.remove(image)

def main():
    if sys.platform != "darwin": sys.exit("This check needs macOS.")
    losses, bad = int(sys.argv[1]) if len(sys.argv) > 1 else 12, 0
    program = build()
    for kind in ("APFS", "HFS+"):
        folder = tempfile.mkdtemp(prefix="power-loss-")
        mount, writer, device = os.path.join(folder, "volume"), None, None
        try:
            device = volume(kind, mount)
            log = os.path.join(folder, "steps.txt")
            with open(log, "w") as out: writer = subprocess.Popen(ARM + [program, "write", mount], stdout=out, stderr=subprocess.DEVNULL)
            good, reports = 0, []
            for n in range(losses):
                time.sleep(0.4 + 0.13 * (n % 5))
                if writer.poll() is not None: raise RuntimeError("the program that writes stopped")
                writer.send_signal(signal.SIGSTOP)
                time.sleep(0.05)
                steps = len(re.findall(r"^done", open(log).read(), re.M))
                found = after_power_loss(program, device, folder)
                writer.send_signal(signal.SIGCONT)
                # The next change can have been synced although its call has not returned.
                if found in (expected(steps), expected(steps + 1)): good += 1
                else: reports.append(f"  after {steps} changes: " + (found if isinstance(found, str) else f"{len(found)} records, {len(expected(steps))} confirmed"))
            print(f"{kind}: {good} of {losses} power losses kept every confirmed change ({steps} changes)", *reports, sep="\n", flush=True)
            bad += losses - good
        finally:
            if writer: writer.kill(); writer.wait()
            run("umount", "-f", mount, check=False)
            if device: run("hdiutil", "detach", "-force", device, check=False)
            shutil.rmtree(folder, ignore_errors=True)
    sys.exit(1 if bad else 0)

main()
