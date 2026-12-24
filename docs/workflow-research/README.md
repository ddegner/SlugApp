# Photographer workflow research

**Research and proposals.** Chapters 1–5 document the reference app and compare features. [Chapter 6](06-functional-design.md) proposes a design for Slug:. Use the [design philosophy](../design-philosophy.md) and [design reference](../design-reference.md) for current Slug: decisions.

This research documents how the Camera Bits reference app supports high-volume photography from card or folder through review, captioning, external editing, and delivery. It combines a live inspection of the installed Mac app, a read-only examination of its bundle, and Camera Bits’ manual and release documentation.

**Live reference**  Camera Bits version 2026.6, build 9175 (2cfdfbb), inspected November 24, 2026. The active installation presented the standard browsing and review workflow. Camera Bits ships the build as a universal All-in-One binary, and the historical Plus catalog appears in the vendor material. [Build announcement](https://forums.camerabits.com/index.php?topic=17231.0) · [Plus availability notice](https://home.camerabits.com/photo-mechanic-plus-is-no-longer-available-for-purchase/)

## Documents

| Chapter | What it covers |
| --- | --- |
| [01 · Product and workflows](01-product-and-workflows.md) | What photographers use it for, what a logical capture contains, and how ingest, culling, metadata, naming, editing, delivery, and Plus cataloging fit together. Includes concrete newsroom, event, tethered, production, and archive scenarios. |
| [02 · Live Mac interface map](02-macos-interface-map.md) | All eight top-level menus and their command families, Contact Sheet and Preview controls, thumbnail and folder right-click menus, and workflow dialog walkthroughs. Use it to look up a label or action. |
| [03 · Performance and technology](03-performance-and-technology.md) | Embedded camera previews, optional RAW rendering, memory and disk caches, I/O, background ingest, and native bundle/framework evidence. Includes a comparative benchmark plan. |
| [04 · Live Settings map](04-settings-map.md) | All twelve Settings pages on the installed build. Includes file-write and sidecar policies, cache layers, renderer choices, and configurable shortcut groups. |
| [IPTC and XMP field parity](04-iptc-field-parity.md) | Every field in the installed Info and Template registries, with XMP representations, legacy mappings, Slug: coverage, and verification requirements. |
| [05 · Documented behaviors and shortcuts](05-documented-behaviors-and-shortcuts.md) | Camera Bits’ descriptions of gestures, modifier keys, shortcuts, dialogs, utilities, and conditional capabilities. Includes historical Plus catalog controls. |
| [06 · Functional design](06-functional-design.md) | Proposed functional requirements for an independent Mac photographer workflow app, including data ownership, durable versus transient state, operation recovery, responsiveness, and acceptance criteria. |

## Findings

- **The first visible image is the main performance milestone.** A photographer can open a folder in place and start reviewing camera-generated previews embedded in RAW files. Optional RAW rendering, memory/disk and render caches, sort caches, and early browsing during ingest address different sources of delay. Native arm64 and x86-64 builds and several relevant macOS and third-party libraries are directly observable. The app’s internal scheduling, exact decoder choices per format, and comparative timing remain unverified. [Performance and technology](03-performance-and-technology.md)
- **Review is a sequence of fast decisions.** The folder grid, dedicated Preview, filmstrip, keyboard navigation, and auto-advance reduce the steps between seeing a frame and marking it. Selection drives an operation. Tags, ratings, and color classes record decisions. Filters let photographers find the next working set. [Live Mac interface map](02-macos-interface-map.md)
- **Metadata carries the job forward.** IPTC/XMP can travel with the media or in a companion file. Templates fill known job data, variables derive values once per capture, code replacements expand repeated text, and individual captions preserve editorial detail. Pairing, write policy, copy rules, and editor handoff determine which physical files go to the next step. [Product and workflows](01-product-and-workflows.md) · [Live Settings map](04-settings-map.md)

## Evidence and coverage

The live audit inspected all eight menus, twelve preference pages, standard Contact Sheet and Preview controls, contextual menus, and major operation dialogs. Generated JPEGs supported tests of selection, tag filtering, Preview navigation, zoom, and crop-tool activation. The original working tab was restored. Camera hardware, provider transfers, destructive controls, Plus, and proprietary implementation details were not tested live. Installed values describe the observed profile. Vendor documentation supplies defaults and condition-dependent behavior where available. [Live Mac interface map](02-macos-interface-map.md)
