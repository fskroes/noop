# Agent Notes

## iOS Xcode Builds On Small-Memory Macs

The `NOOPiOS` scheme builds the iPhone app, widget extension, and embedded watch targets. Fully
parallel Xcode builds can exhaust memory on small Mac minis.

Use the low-memory helper for local iOS builds:

```bash
Tools/build-ios-low-memory.sh
```

This regenerates the project and runs `xcodebuild` with conservative concurrency:

- `-jobs 1`
- `IDEBuildOperationMaxNumberOfConcurrentCompileTasks=1`
- a workspace-local DerivedData path at `build/ios-low-memory-dd`

If there is clear memory headroom, raise the cap explicitly:

```bash
NOOP_XCODE_JOBS=2 Tools/build-ios-low-memory.sh
```

Do not run a normal fully parallel `xcodebuild -scheme NOOPiOS ... build` on this machine unless the
user explicitly asks for it. If build behavior needs to change, edit `project.yml` first and run
`xcodegen generate`; generated `Strand.xcodeproj` changes alone are not durable.
