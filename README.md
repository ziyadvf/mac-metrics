# Mac Metrics

A small, native macOS menu bar monitor focused on CPU, GPU, and RAM.

## What it does

- Shows CPU, GPU, and RAM percentages as C, G, and R in three independent menu bar buttons. Hover for the full name.
- Click CPU to see every core’s utilization, grouped by the hardware’s Performance/Efficiency identifiers, and a scrollable list of your processes, ordered by CPU usage.
- Click RAM to see a scrollable list of your processes ordered by physical footprint, and current swap usage.
- Force quit a process from either list after confirming the action; macOS may prevent quitting protected processes.
- Click GPU for the selected accelerator’s utilization and driver-reported process activity when available.
- Open Settings from the bottom of a metric panel to control launch at login, visible menu bar metrics, and the refresh interval.
- Samples system totals every five seconds or slower with panels closed. Only the open panel refreshes its process ranking.
- Uses Swift, AppKit, SwiftUI, and system frameworks only. No analytics, network access, or third-party dependencies.
- Uses native Liquid Glass on macOS 26 and newer, with a system material fallback on macOS 14 and 15.

Each metric has its own saved menu bar position. macOS controls ordering; Command-drag the buttons to arrange them. Independent system items cannot be locked into an indivisible group through the public status-item API.

CPU and RAM lists support searching by process name or PID. Values keep updating while you scroll, but row order stays fixed until you return to the top; processes that exit while browsing are marked Ended for one refresh before being removed. Process scanning runs away from the UI thread, visible-row icons load after scrolling settles, and rows align when scrolling stops. Subtle hover and row transitions respect Reduce Motion; popovers still open without animation.

## Percentage conventions

- System CPU and each core use busy tick deltas divided by total tick deltas (0–100%).
- Process CPU uses Mach absolute-time deltas converted to nanoseconds, divided by monotonic elapsed time and the number of logical cores. Values are a percentage of total CPU capacity; one fully occupied core on an 8-core Mac is 12.5%.
- RAM usage is non-purgeable anonymous app pages plus wired and compressed storage, divided by physical RAM. Reclaimable file cache is excluded.
- Each process’s RAM percentage is its physical footprint divided by physical RAM. Swap is disk-backed memory and is shown separately as used / allocated swap.
- Core classifications come from the machine’s CPU registry identifiers. If those are unavailable, cores appear in a generic group.

## GPU data limits

macOS does not offer a stable public API for per-process GPU utilization. GPU utilization comes from a graphics accelerator’s IORegistry performance statistics when available. On Macs with multiple accelerators, the popover identifies the source of the utilization reading. The GPU menu bar item shows an em dash when the driver does not expose a recognized utilization value. The GPU process list uses driver-reported GPU time when exposed. These counters have limited coverage and may span multiple accelerators, so they are not a breakdown of the selected accelerator’s utilization.

## Build and install

Requirements: macOS 14 or newer and Xcode Command Line Tools (or Xcode).

```sh
git clone https://github.com/ziyadvf/mac-metrics.git
cd mac-metrics
Scripts/build.sh
open dist/MacMetrics.app
```

To install for the current user, run `Scripts/install.sh`. It copies the app into `~/Applications` and launches it. The app is an ad-hoc signed local build until you sign it with your own Apple Developer ID. Launch at login is off by default and can be enabled in Settings.

The app icon is included in `Resources/AppIcon.icns`. To regenerate it after changing the vector artwork, run `Scripts/generate-icon.sh`.

## Footprint choices

- Process polling runs only for the open panel. Recent rankings are kept briefly for reopening.
- Sampling runs every three seconds or slower with a panel open and every five seconds or slower with panels closed.
- The app makes no network requests and includes no external libraries or embedded web view.
- The executable is compiled in release mode by `Scripts/build.sh`.
