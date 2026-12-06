# Official WPT WinterTC Test Runner

Runs official Web Platform Tests (`*.any.js`) against `ff` using `wpt/resources/testharness.js`.

## Setup

Sparse-clone the WinterTC suites from `web-platform-tests/wpt`:

```bash
git clone --depth 1 --filter=blob:none --sparse https://github.com/web-platform-tests/wpt.git /tmp/wpt
git -C /tmp/wpt sparse-checkout set \
  resources dom/abort dom/events encoding compression \
  streams/queuing-strategies FileAPI/blob FileAPI/file \
  url webidl/ecmascript-binding
```

## Run

```bash
node test/wpt/runner.mjs --wpt=/tmp/wpt --ff=./zig-out/bin/ff
```

Or run a single suite:

```bash
node test/wpt/runner.mjs --wpt=/tmp/wpt --ff=./zig-out/bin/ff encoding
```
