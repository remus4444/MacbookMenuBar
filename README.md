# MacbookMenuBar
A repository for custom menu bar modules used for my macbook.

## MenuStats
Live CPU, memory, GPU, network, temperature and battery displays, each with a mini graph.
Click one for a larger graph, details and the top apps.

Needs an Intel Mac on macOS 13 or later (temperature sensors use Intel names) and
Apple's Command Line Tools (`xcode-select --install`).

```
./build.sh
```

This builds `MenuStats.app` into `~/Applications` and opens it. Run it again after any change.
Update rate, graph length and colours are at the top of `MenuStats.swift`.
