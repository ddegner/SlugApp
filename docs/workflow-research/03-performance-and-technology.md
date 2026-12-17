# Reference performance and technology

**Reference build**  Camera Bits version 2026.6, build 9175 (2cfdfbb), macOS Universal binary\
**Research date**  November 24, 2026

The reference app gets a photographer to a usable image quickly by opening folders in place and displaying camera-generated previews from RAW files. Rendering the sensor data is optional. It also starts the Contact Sheet while an ingest is still copying and uses separate caches for thumbnails, previews, rendered assets, and sort results. These choices reduce both the amount of work needed and the time the user spends waiting for it. Camera Bits identifies storage I/O as the usual bottleneck for this workflow. [Supported File Formats](https://docs.camerabits.com/support/solutions/articles/48000361354-supported-file-formats), [Ingesting Photos](https://docs.camerabits.com/support/solutions/articles/48000207409-ingesting-photos), [Caching Preferences](https://docs.camerabits.com/support/solutions/articles/48001146200-caching-preferences), [System Recommendations & Compatibility](https://docs.camerabits.com/support/solutions/articles/48001080502-system-recommendations-compatibility)

This document distinguishes Camera Bits’ documented behavior, read-only evidence from the installed app bundle, and design implications for an independent implementation. It includes a measurement plan. Performance claims are qualitative and the comparative timings remain unmeasured.

## The work a photographer waits for

| Workflow moment | Documented behavior | Effect on the photographer |
| --- | --- | --- |
| Open a job on disk | Open an existing folder directly as a Contact Sheet. Filename is the default and fastest documented sort. | Begin reviewing an existing job immediately, including folders created by another tool. A catalog is optional. [Contact Sheets](https://docs.camerabits.com/support/solutions/articles/48000207551-contact-sheets-an-overview), [Sorting Methods](https://docs.camerabits.com/support/solutions/articles/48001143290-sorting-methods-making-arrangements) |
| Make the first pass | Show camera-generated image data. The Contact Sheet quality setting can use the small EXIF thumbnails or generate and cache higher-resolution thumbnails. | Scan the grid at the quality needed to recognize scenes, action, and expressions. [Supported File Formats](https://docs.camerabits.com/support/solutions/articles/48000361354-supported-file-formats), [Contact Sheet Preferences](https://docs.camerabits.com/support/solutions/articles/48001145135-contact-sheet-preferences) |
| Compare frames | Preview supports fit, zoom, navigation, and two-up comparison, with metadata and a thumbnail strip available alongside the images. | Assess similar expressions, focus, or composition and record decisions in the same window. [Preview Window](https://docs.camerabits.com/support/solutions/articles/48001144384-the-preview-window) |
| Inspect a difficult RAW | Optionally request a rendered preview, including on demand or when the embedded preview is small on macOS. | Spend extra time on the images whose camera preview lacks enough detail for a reliable decision. [RAW Rendering](https://docs.camerabits.com/support/solutions/articles/48000361383), [Render Cache Preferences](https://docs.camerabits.com/support/solutions/articles/48001146201-render-cache-preferences) |
| Browse while copying | A background ingest can open the primary destination’s Contact Sheet as soon as images begin to arrive. | Start culling a first card while more images finish copying. Optional secondary copying and incremental ingest remove repetitive file handling. [Ingesting Photos](https://docs.camerabits.com/support/solutions/articles/48000207409-ingesting-photos) |
| Hand off selects | Persist captioning and classification in standard metadata where the format and selected preferences support it. Send the relevant source files to an external editor or generate output files. | Preserve decisions across tools and avoid developing or exporting an entire shoot just to select a subset. [IPTC/XMP Preferences](https://docs.camerabits.com/support/solutions/articles/48001146198-iptc-xmp-preferences), [Launching Preferences](https://docs.camerabits.com/support/solutions/articles/48001145596-launching-preferences), [Save As](https://docs.camerabits.com/support/solutions/articles/48001077663) |

## Image pipeline

### Camera previews, rendered RAW, and output

This diagram shows the input and output paths a photographer can choose. It describes the workflow at the feature level.

```mermaid
flowchart LR
    Raw["RAW file"] --> Thumbnail["Small EXIF thumbnail"]
    Raw --> Embedded["Camera-rendered preview"]
    Raw --> Rendered["Optional RAW rendering"]
    Thumbnail --> Sheet["Contact Sheet"]
    Embedded --> Sheet
    Embedded --> Preview["Preview window"]
    Rendered --> Sheet
    Rendered --> Preview
    Embedded -->|When JPEG| Extract["Extract embedded JPEG"]
    Embedded --> Output["Save As derivative"]
    Rendered --> Output
```

There are up to three distinct image representations to think about during review.

1. **Small embedded thumbnail.** With high-quality thumbnails disabled, Camera Bits says the Contact Sheet displays the small EXIF thumbnails. This favors recognition and density. Turning the setting on caches a higher-resolution thumbnail. The separate sharpening preference adds processing. [Contact Sheet Preferences](https://docs.camerabits.com/support/solutions/articles/48001145135-contact-sheet-preferences)
2. **Camera-rendered preview.** For typical RAW files, the reference app displays the JPEG embedded by the camera. The file format documentation also identifies Canon HDR-PQ CR3 files containing embedded HEIF. Some Hasselblad 3FR files require RAW rendering because they lack a usable embedded preview. A camera preview can be smaller than the sensor image and represents the camera’s rendering choices. [Supported File Formats](https://docs.camerabits.com/support/solutions/articles/48000361354-supported-file-formats), [RAW Rendering](https://docs.camerabits.com/support/solutions/articles/48000361383)
3. **Rendered RAW preview.** Camera Bits documents Apple ImageIO and Adobe DNG Converter as macOS choices, and Adobe DNG Converter on Windows. The macOS policies are always, on demand, and when the embedded preview is small. The default shortcut for an on-demand render is **Q**. Adobe DNG Converter can reflect supported Adobe adjustments when they are available to it in metadata. An adjustment stored only in an external catalog is outside that file-based handoff. [RAW Rendering](https://docs.camerabits.com/support/solutions/articles/48000361383)

Using the camera’s existing preview skips the work of reconstructing an RGB image from the sensor mosaic and applying a RAW-development pipeline. The app still has to identify the representation, read the bytes, decode the compressed image, and display it. Depending on the requested view, it may also resize, orient, sharpen, or color-manage the image. Camera Bits describes an intermediate low-resolution preview visible while a larger image loads. This documents a visible quality transition and leaves the exact loader implementation open. [Supported File Formats](https://docs.camerabits.com/support/solutions/articles/48000361354-supported-file-formats), [Slow Rendering](https://docs.camerabits.com/support/solutions/articles/48000828176-slow-rendering), [Color Management](https://docs.camerabits.com/support/solutions/articles/48000341324)

**Extract JPEG Previews from RAW Photos** copies the existing JPEG without recompressing its image data. The extraction dialog can add metadata, so the complete output file can differ from the embedded data. **Save As** creates a derivative with selected crop, scaling, sharpening, color conversion, and format options. When saving from RAW, the user can choose the embedded preview or request RAW rendering if it is enabled and available. The derivative’s maximum usable detail depends on that source. This distinction matters when a fast JPEG is enough for an editor’s reference and the client needs a separate full-resolution delivery. [Extracting and saving JPEGs](https://home.camerabits.com/two-ways-to-convert-raw-files-to-jpeg-using-photo-mechanic/), [Save As](https://docs.camerabits.com/support/solutions/articles/48001077663)

### Paired captures and metadata

A RAW and JPEG, or a RAW and HIF, can appear as a single Contact Sheet item and be split for inspection. Viewing, choosing the metadata source, opening in an external editor, and choosing an image source for output are distinct behaviors controlled by their respective settings. One logical capture can therefore stand for several files with different roles. The number of grid cells can differ from the number of files on disk. [View Menu](https://docs.camerabits.com/support/solutions/articles/48001282952-view-menu), [IPTC/XMP Preferences](https://docs.camerabits.com/support/solutions/articles/48001146198-iptc-xmp-preferences), [Launching Preferences](https://docs.camerabits.com/support/solutions/articles/48001145596-launching-preferences), [Save As](https://docs.camerabits.com/support/solutions/articles/48001077663)

Camera Bits documents XMP sidecars as the usual default for writing metadata to RAW formats other than DNG. Format and settings determine whether metadata can or should be embedded. JPEG, TIFF, and PSD support embedding, and some RAW formats offer choices about modification and sidecar synchronization. A caption or rating edit and an output image render are different workloads. A sidecar update can avoid modifying the RAW file when the selected policy uses the sidecar alone. [Supported File Formats](https://docs.camerabits.com/support/solutions/articles/48000361354-supported-file-formats), [IPTC/XMP Preferences](https://docs.camerabits.com/support/solutions/articles/48001146198-iptc-xmp-preferences)

## Cache and I/O behavior

| Layer or operation | Camera Bits documents | Practical trade-off |
| --- | --- | --- |
| Memory cache | A configurable RAM budget for caching and previewing. | Memory retained for review competes with the external editor and other jobs on the same Mac. |
| Thumbnail disk cache | Configurable location, size, reserve space, expiry, and empty-on-quit behavior. | Persistence makes repeated access possible. A large retained cache can add startup or shutdown work, including expiry checks, and consume disk space. |
| Render cache | Separate size, age-based cleanup, and manual clearing for rendered assets. Camera Bits calls out DNG Converter previews and slower-to-render HIF. | A photographer who repeatedly revisits expensive renders benefits more from retention than someone who passes through each job once. |
| Sort cache | Retains sort information for large folders, with a limit and explicit clearing. | Reopening a sorted folder can avoid gathering the same keys again. |
| Filename vs. capture-time sort | Filename sort is the default fast path. Camera Bits engineer Kirk Baker explains that capture-time sorting must gather metadata from every item before completing the sort. | A cold card or remote folder can feel slow even when the thumbnail decoder is fast. A multi-camera sequence may justify the metadata read. |
| Rescan on resume | Can scan open files for outside changes. Manual Rescan is available. | The grid can reflect an editor’s changes automatically at the cost of checks when switching back to the app. |
| Preview display and synchronization | Color management, sharpening, highlight and shadow overlays, and syncing selection or scroll can affect the amount of work done while stepping through photos. | One-to-one comparisons need identical display and synchronization settings if they are meant to measure responsiveness. |

[Caching Preferences](https://docs.camerabits.com/support/solutions/articles/48001146200-caching-preferences), [Render Cache Preferences](https://docs.camerabits.com/support/solutions/articles/48001146201-render-cache-preferences), [Sorting Methods](https://docs.camerabits.com/support/solutions/articles/48001143290-sorting-methods-making-arrangements), [Camera Bits engineering explanation of capture-time sorting](https://forums.camerabits.com/index.php?topic=17011.0), [Contact Sheet Preferences](https://docs.camerabits.com/support/solutions/articles/48001145135-contact-sheet-preferences), [Slow Rendering](https://docs.camerabits.com/support/solutions/articles/48000828176-slow-rendering), [Color Management](https://docs.camerabits.com/support/solutions/articles/48000341324)

Read performance includes directory enumeration, metadata and sidecar lookups, preview data access, and format-specific decoding. The impact of many small reads can be different from a sequential file copy. Comparing a first browse with an immediately repeated copy can also conflate application-level and operating-system caching. Camera Bits lists long HEIF/HEIC renders and stalls while preloading metadata for large operations among known issues. [System Recommendations & Compatibility](https://docs.camerabits.com/support/solutions/articles/48001080502-system-recommendations-compatibility), [Camera Bits discussion of storage and OS cache effects](https://forums.camerabits.com/index.php?topic=17011.0), [Known Issues](https://docs.camerabits.com/support/solutions/articles/48001248753-known-issues)

The overlap between ingest and review is documented. Live Ingest also exposes a file-stability delay and can wait for paired arrivals when using sequence-based renaming. These controls address a real workflow race, since a file can exist in the watched folder while a tethering sender is still writing it. The public guides establish that the jobs can overlap and that the app surfaces task progress. They leave details such as worker counts and read scheduling unspecified. [Ingesting Photos](https://docs.camerabits.com/support/solutions/articles/48000207409-ingesting-photos), [Live Ingest](https://docs.camerabits.com/support/solutions/articles/48000341503-live-ingest)

## Installed macOS stack

The following results came from the installed app’s property list, executable format and load commands, and bundle directory listing. The main executable is a native Mach-O Universal binary with `x86_64` and `arm64` slices. Its bundle identifier is `com.camerabits.PhotoMechanic`. The property list and Apple Silicon build record both declare macOS 13.1 as the minimum. Camera Bits’ release notes corroborate the version, architectures, and OS requirement. The installed binary identifies available components. Runtime paths remain open questions. [Camera Bits build 9175 announcement and release notes](https://forums.camerabits.com/index.php?topic=17231.0)

| Observed evidence | What it supports |
| --- | --- |
| Cocoa, AppKit, Foundation, CoreFoundation, and the Objective-C and C++ runtimes are direct dependencies of the main executable. The bundle has a `ContactSheetViewController.nib` resource. | There is a native AppKit footprint in the macOS UI and the executable links both language runtimes. The exact division of code by language remains unknown. |
| CoreGraphics, QuartzCore, CoreText, ImageIO, ColorSync, and Accelerate are direct dependencies. | The executable can use Apple graphics, image, color, and numerical libraries. ImageIO is explicitly documented as one RAW-rendering option. The graphics API for the main grid and the operations that use CPU vectorization or GPU acceleration remain unverified. [RAW Rendering](https://docs.camerabits.com/support/solutions/articles/48000361383) |
| Direct bundled image dependencies include `libjpeg`, `libpng`, `libtiff`, `libheif`, `libde265`, `libwebp`, Little CMS (`liblcms2`), and OpenCV 4.7 core and image processing. | The executable links conventional codec, color-management, and image-processing libraries. The decoder per format, the specific uses of OpenCV, and any JPEG SIMD optimizations remain unverified. |
| AVFoundation, CoreMedia, AVFAudio, AudioToolbox, and SDL3 are direct dependencies. | These are media-related components. Camera Bits documents video playback on macOS. The observed library list leaves the visual and playback pipeline boundaries unspecified. [Supported File Formats](https://docs.camerabits.com/support/solutions/articles/48000361354-supported-file-formats) |
| XMPCore and XMPFiles frameworks are linked. DiskArbitration and other macOS service frameworks are present. | This corroborates that XMP and system integration are part of the native executable’s available stack. The preference documentation defines the supported read/write behavior by file type. [IPTC/XMP Preferences](https://docs.camerabits.com/support/solutions/articles/48001146198-iptc-xmp-preferences) |
| The executable links Ruby 2.0 and WebKit. The installed bundle also contains template directories and a Ruby runtime directory. | Camera Bits documented Ruby-based HTML exporter templates when the feature was introduced. Current documentation covers custom HTML/CSS templates and variable expansion. The current implementations of individual exporters and upload providers remain unverified. [Camera Bits’ original template announcement](https://forums.camerabits.com/index.php?topic=1105.0), [Custom HTML/CSS Templates](https://docs.camerabits.com/support/solutions/articles/48000341353-exporting-web-galleries-with-a-custom-html-css-template) |
| ShortcutRecorder, Sparkle, BugSplat, GTK/GDK, GLib, Clutter, Pango, and Cairo also appear in the arm64 link list. | The macOS executable includes native utility frameworks and cross-platform dependencies. The respective uses of the UI libraries across Contact Sheet, Preview, dialogs, and catalogs remain unverified. |

Camera Bits introduced the production Universal binary in October 2024. The company says substantial sections were rewritten, identifies faster handling of complex formats such as HEIF and PNG on Apple Silicon, and describes storage I/O as the typical limit even when discussing native CPU gains. The announcement describes the rewrite at product level. Per-component changes and benchmark results for the installed build remain unknown. Build 9175 added read-only AVIF and JPEG XL support according to the release notes. The backend for those two formats remains unverified. [Apple Silicon announcement](https://home.camerabits.com/photo-mechanic-now-apple-silicon-native/), [What’s New](https://home.camerabits.com/whats-new-in-photo-mechanic/), [Build 9175 release notes](https://forums.camerabits.com/index.php?topic=17231.0)

Set the app bundle path to reproduce the local bundle observations.

```sh
app='/path/to/reference-app.app'
executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")"
exe="$app/Contents/MacOS/$executable"
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$app/Contents/Info.plist"
file "$exe"
vtool -arch arm64 -show-build "$exe"
otool -arch arm64 -L "$exe"
```

## Plus catalog indexing

The standard edition can browse folders directly. The Plus entitlement adds a separate persistent catalog of references and metadata across folders and volumes. Its optional proxy thumbnails and previews allow previously indexed material to remain viewable when the source is offline. A catalog scan can expose indexed results incrementally, with preview generation and metadata updates able to continue after a sync initiates them. This catalog is a different persistence layer from the thumbnail, render, and sort caches used for ordinary review. The public documentation identifies a `catalog.pmdb` database file and describes SQL query planning. The engine and schema remain unverified. [Introduction to Catalogs](https://docs.camerabits.com/support/solutions/articles/48001078324), [Catalog Management](https://docs.camerabits.com/support/solutions/articles/48001179060-catalog-management), [Catalog Sync](https://docs.camerabits.com/support/solutions/articles/48001161171), [Moving a Catalog](https://docs.camerabits.com/support/solutions/articles/48001168255)

Build 9175 ships as an All-in-One application. The executable path and build identify the installed package. Catalog availability depends on the active edition. Camera Bits stopped selling Plus in February 2026 and attributed the decision to instability in a now-unsupported third-party technology used by the catalog. The identity of that component remains unverified. Existing Plus products and ordinary Contact Sheet browsing need separate coverage when documenting capabilities. [Build 9175 announcement](https://forums.camerabits.com/index.php?topic=17231.0), [Plus availability notice](https://home.camerabits.com/photo-mechanic-plus-is-no-longer-available-for-purchase/)

## Performance requirements for an independent design

These are design implications from the observed product behavior and vendor descriptions. Their implementation choices are independent of Camera Bits’ internals.

- **Measure time to a useful first view.** Show the folder and an actionable first set of thumbnails early. Preserve interruptible scrolling and keyboard navigation while additional previews or metadata load. Compare initial filename sorting with sortable metadata that must be read from each file.
- **Prefer the lightest representation that answers the user’s question.** A thumbnail supports quick recognition. A larger camera-rendered preview supports most culling. A rendered RAW can answer a focus or color question when the embedded representation falls short. Keep visual quality and provenance intelligible through fit, zoom, and two-up behavior.
- **Protect interactive work from batch load.** Bound pending decode and file-I/O work, give visible or selected items priority, and discard stale results when the window, tab, or selection changes. A nearby-frame prefetch policy is a candidate to measure in an independent design. Camera Bits’ public behavior leaves its own policy unspecified.
- **Model the logical capture and its physical files.** Define distinct policies for which file to display, where metadata comes from, which file enters an editor, and which files move or copy together. Test a pair that arrives in stages and a capture with a missing sidecar.
- **Keep derived data rebuildable and bounded.** A cache identity needs the source identity and version, requested representation, and relevant rendering options. Invalidation must pick up a replaced source, a newly discovered pair, and an external metadata edit. Track disk use and background work along with warm interaction latency.
- **Keep transfer outcomes distinct.** Display when the first primary files are available for review, and separately surface what completed on each destination. Use the visible Contact Sheet entry to confirm browse availability and the per-destination result to confirm each copy.

### Comparative measurement plan

Use authorized fixtures that cover JPEG, representative RAW with a large embedded JPEG, RAW with a small or missing preview, HEIF, RAW+JPEG pairs, and XMP sidecars. Record format, file count, total bytes, embedded and output dimensions, storage connection, and app settings. Include a previously untouched folder and separately label the conditions for repeated access and process restarts. A new app session can still benefit from the OS file cache.

| Scenario | Measurements | Controlled comparisons |
| --- | --- | --- |
| Open and scroll a folder | Time to first usable thumbnail, first viewport filled, completeness after scrolling, p95 response to scroll input | Filename vs. Capture Time, small vs. high-quality thumbnails, local SSD vs. removable media, newly opened vs. already browsed |
| Cull consecutive stills and bursts | Median and p95 delay from input to visible image, delay to final preview quality, skipped or stale images during repeated keypresses | Fit vs. zoom, one-up vs. two-up, color management and overlays, next vs. previous, idle vs. concurrent transfer |
| Render RAW | Latency to first image and to rendered detail, peak memory, cache size increase | Embedded preview, ImageIO when available, Adobe DNG Converter when configured, first render vs. repeat |
| Ingest and review | Time to first reviewable photo, per-destination completion, copy throughput, review latency while copying | One vs. two destinations, mixed pairs, large card, late partner arrival in Live Ingest |
| Caption and hand off | Time to save a rating or caption and advance, batch throughput, metadata verified by an independent reader, paired-file correctness | Sidecar vs. supported embedded metadata, selected vs. whole job, external-edit and rescan |

Report response latency separately from total throughput. An app can feel quicker because it shows the first useful frame earlier even when bulk ingest or full-quality rendering takes the same time. Use timings from these defined scenarios to quantify that difference.
