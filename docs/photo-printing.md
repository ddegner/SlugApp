# Printing a sequence of photographs

**Print Layout guide.** The [design reference](design-reference.md#define-exactly-where-responsibility-ends) specifies the print and PDF handoff. The roll measurements below come from an offline prototype and serve as test cases for the layout engine.

**Choose the photographs once. Show the finished piece of paper. Preserve the framing and physical dimensions the photographer approved.** A print might be a 4 × 6, a page of proofs or a long row of pictures. The order and the meaning of a white border should stay the same.

## From selection to paper

1. **File → Print…** (⌘P) opens **Print Layout** with the [photos targeted by Print](design-reference.md#targets). In Preview, Compare and Light Table inspection, the displayed candidate prints alone, even if it belongs to a larger selection.
2. Take an ordered snapshot. On the Contact Sheet or Light Table, use the selected photos in the current results, in display order. A pinned comparison or a tag alone never adds a print. For the whole Light Table, press ⌘A there, then ⌘P.
3. Give the paper preview the full width beside a narrow layout inspector. The preview starts in **Fit All** for every layout. Show page navigation only for multiple pages. Photo membership and order are read-only here. To change either, return to Review and invoke ⌘P again. Keep the layout choices and build a fresh snapshot. Changing a filter while looking at a layout cannot change the pending job.
4. Show photo count and sheet count or roll length beside **Print…**. This button opens the macOS Print panel, which also offers PDF output. Canceling the panel returns to the same layout. Print Layout closes once macOS accepts the complete job or Slug verifies the saved PDF. Prints, Contact Sheet, and Strip each remember their last printer, paper, orientation, and measurements. Choosing a printer keeps the current page type. As Shot is the initial orientation in each type.

**Printing from a [remote folder](slug-server.md#review-and-edit).** Keep the folder connected until the job finishes. Read-only access is enough. For a RAW and JPEG pair, Slug uses the paired-image preference you had when you opened Print Layout. The Mac can lay out most JPEGs using their recorded dimensions and server previews. RAWs and files without reliable dimensions need a temporary copy for measurement. For the final PDF, Slug fetches the chosen originals for the requested pages, one at a time. Each temporary copy is removed after use.

The [Print command](../Sources/FrameReviewApp/Printing/PrintLayoutModel.swift) uses the [shared file targets](../Sources/FrameReviewApp/Review/ReviewPhotoDrag.swift) and [selection order](../Sources/FrameReviewApp/Review/ReviewTab.swift). Screen wrapping and zoom have no physical meaning.

## Where each decision belongs

| Surface | Responsibility |
| --- | --- |
| Review | Which photographs to print and their order. |
| Print Layout in Slug | Paper dimensions, image placement, orientation, framing, borders, gaps and labels. |
| [macOS Print panel](https://developer.apple.com/documentation/appkit/nsprintpanel) and driver | Final printer, copies, page range, paper source and type, quality, color, Photo rendering and all device-specific controls. |

Use **Format for** and **Paper** together, following the [Mac Page Setup model](https://developer.apple.com/documentation/appkit/nspagelayout). Populate Format for from [NSPrinter.printerNames](https://developer.apple.com/documentation/appkit/nsprinter/printernames). Offer **Any Printer** for standard sizes and PDF layout. Picking a queue supplies the paper choices and printable limits for this job. Keep the same printer and paper as the starting values in the system panel. Leave global printer defaults untouched.

Refresh the queue list when the window opens. A listed queue may be offline. If the destination disappears or a change in the system panel would alter framing, margins, page count or scale, show the changed layout for review before printing. Preserve work when the panel is canceled. A change to rendering alone has no effect on the placement of photos.

## Three layouts in one window

| Layout | What stays fixed | Most useful controls |
| --- | --- | --- |
| **Prints** | One picture per sheet by default. An exact image box, such as 5 × 7 on Letter, stays that size when paper changes. | Fit to paper or standard/custom size, white border, Fit or Fill, reposition crop. |
| **Contact Sheet** | Grid, margins and spacing. More photos add pages in reading order. | Columns × rows, including 1 × 2 and 2 × 1, Fit to Cell or an exact print box, gap, and filenames. |
| **Strip** | Roll width, edge border and gap. Each frame keeps its aspect ratio. | Row or column, photo orientation, border, gap, **Cut apart**. A sheet printer can fit a strip as a row or column on each sheet. |

Start in Prints on first use. When Strip has no previous setup, prefer a configured roll queue from the Mac's printer list. A bordered roll starts at 5 mm for each edge and gap. Prints uses a 5 mm margin. Contact Sheet starts with 3 × 4, 10 mm margins, 5 mm gaps, and filenames. Measurement fields accept decimals and fractional inches, with up and down controls that step by 1 mm or 1/16 inch.

**Fit** shows the entire image. Uneven white space is correct when the aspect ratios differ. **Fill** shows a movable crop and the number of affected photos. For example, a 3:2 image on 6 × 4 inch paper with a ¼ inch minimum border fits at 5¼ × 3½ inches. Equal ¼ inch borders need a small crop. Borderless is a separate paper capability and some drivers enlarge the image. Show this before printing.

Measure borders from the paper edge. A 5 mm request on a printer with a 3 mm minimum leaves 5 mm total. Intersect the requested area with the printer's imageable area. If exact size or symmetry cannot be met, show the actual result and offer a new size or paper. Keep cut lines and guides off the print unless explicitly enabled.

## Photo orientation is independent of the paper

Give every layout a **Photo orientation** choice. The default favors reading the photographs together. The other two choices favor cutting a stack of similar prints.

| Choice | What happens to the photo |
| --- | --- |
| **As shot (upright)** | Match the orientation shown in Review. A portrait stays upright beside an upright landscape. |
| **All horizontal** | Turn only portrait photos a quarter turn on the paper. |
| **All vertical** | Turn only landscape photos a quarter turn on the paper. |

Resolve the source orientation, including EXIF rotation and mirroring, exactly once. Use the displayed aspect to choose the optional clockwise turn. Leave squares alone. Compute dimensions *after* that turn. The paper preview shows the actual sideways frames and estimates roll length for each orientation. Keep labels legible in the reading direction.

Matching proportions give matching dimensions. A 3:2 and a 4:3 photo can share a width and still have different heights. Preserve both compositions by default. If identical rectangles are essential, offer a fixed box with Fit or an explicit Fill crop.

## The roll case

Choose **Strip direction** separately. A **Column** holds width constant and varies height. A **Row** holds height constant and varies width. Turn the completed row once for the feed, after laying out the individual photos. Turning the paper back restores the intended left-to-right order. In As shot mode every face is then upright.

On 110 mm stock, start with **5 mm white edges** and **5 mm between photos**. For **Cut apart**, link the gap to twice the border. A cut halfway through a 10 mm gap then leaves 5 mm on each print. Allow an independent gap for an intact strip. Add both end borders exactly once.

| Two 3:2 landscapes with a 2:3 portrait between them | Image lengths along the roll | Designed paper size |
| --- | --- | --- |
| Column, as shot | 66.67, 150, 66.67 mm | 110 × 303.33 mm |
| Row, as shot | 150, 66.67, 150 mm | 110 × 386.67 mm |
| Column, all horizontal | 66.67 mm each | 110 × 220 mm |
| Column, all vertical | 150 mm each | 110 × 470 mm |
| Column, as shot, cut apart | 66.67, 150, 66.67 mm | 110 × 313.33 mm |
| Column, all horizontal, cut apart | 66.67 mm each | 110 × 230 mm |

Calculate with unrounded dimensions. These are page lengths before tear-off feed. The [Phomemo M04S](https://phomemo.com/products/m04s) accepts 53, 80 and 110 mm rolls at 300 dpi. The inspected M04S Print 1.0 Mac queue advertises one configured width at a time, 50, 100 and 150 mm named lengths, and a 10 to 5,548 mm custom range. It reserves 3 mm per side. The 110 mm head has 1,232 dots. Use the more conservative 104 mm printable span. A 100 mm picture needs about 1,181 pixels across at 300 ppi.

Slug calculates one continuous custom page per strip. Treat 5,548 mm as a software ceiling. For excessive length, propose breaks between images and show the extra feeds. Verify each segment's actual page length before submitting it.

For a strip on the M04S, Slug requests **Rendering → Photo**, **Roll Length → Use Paper Size** and **Trim Trailing Blank Paper → Off** at actual size unless the Print panel supplies an explicit choice. **Fit Content to Roll** crops white borders and stretches the visible content across the head. **Text** turns gray into solid black or white. Keep M04S Print running and choose the dither, tone, contrast, density and tear-off feed there or in **Printer Options**. Slug hands off continuous-tone images. The layout previews geometry, with no promise of matching the final dot pattern.

### What the prototype proved

An isolated SwiftUI page rendered to PDF through `ImageRenderer` and then through the local M04S `renderRollPDF` path. The test used three sample photos, Photo mode, Blue noise, the 110 mm calibration and no trailing trim. Measurements locate the first and last marked dots, so pale edges and rounding affect the result.

- The 303.33 mm fixed page generated 1,232 × 3,582 dots. The end borders measured 4.91 and 4.83 mm. **Fit Content to Roll** refit the visible ink, leaving 0.25 and 0.34 mm.
- With upright photos, the row generated 1,232 × 4,566 dots. The cut-apart column kept 9.82 and 9.91 mm gaps.
- All six combinations of strip direction and photo orientation rendered to within one dot of their intended lengths. For a stack of small prints, **Column → All horizontal → Cut apart** produced a 230 mm page with 9.99 and 10.08 mm gaps. The portrait was the only rotated photograph.
- A separate sandboxed AppKit test with Printing enabled enumerated the two configured queues. The laser queue reported 4.32 mm margins on Letter and A4. The roll queue reported 3 mm side margins on the named 110 × 50, 100 and 150 mm pages. A separate custom-size probe returned zero margins, so carry forward the verified roll minimum.

This exercised the local PDF renderer. AppKit print-to-file checks on the M04S and Brother queues also preserved the planned page dimensions and borders. Physical transport, feed, and paper output still need a hardware check.

## SwiftUI and the printing system

- **Commands and window.** Use the existing [command routing](../Sources/FrameReviewApp/AppShell/ReviewCommands.swift) and shortcut catalog in [SwiftUI's print group](https://developer.apple.com/documentation/swiftui/commandgroupplacement/printitem). Preserve Page Setup if replacing the group. Follow the [other scenes](../Sources/FrameReviewApp/AppShell/FrameReviewApp.swift) with a [Window](https://developer.apple.com/documentation/swiftui/window), immutable ordered captures, observable layout options and an [inspector](https://developer.apple.com/documentation/swiftui/view/inspector%28ispresented%3Acontent%3A%29/).
- **One layout calculation.** Pass source aspects, user intent and paper geometry to a pure Swift function. Produce page bounds, ordered image rectangles, transforms, clipping and label positions in physical points (72 per inch). The preview scales this plan to the window. Use a job-local [NSPrintInfo](https://developer.apple.com/documentation/appkit/nsprintinfo) and its [imageablePageBounds](https://developer.apple.com/documentation/appkit/nsprintinfo/imageablepagebounds). Revalidate if the printer, media, orientation, scaling or pages per sheet change. A changed result needs a fresh preview.
- **Source fidelity.** Count a [RAW+JPEG pair](../Sources/FrameReviewCore/PhotoLibrary.swift) once. Prefer the matching full-resolution raster for a camera JPEG look. Identify embedded RAW previews explicitly and show effective ppi after cropping. Preserve orientation and embedded profiles. Decode from the selected source for output, independently of the [screen cache](../Sources/FrameReviewApp/Preview/PreviewRequestPlan.swift). Retain folder access and check file revisions. Flag missing files and changed captions in place. Never silently skip or substitute a frame.
- **Output.** Prepare pixels off the main actor and draw the approved rectangles into a file-backed Core Graphics PDF. The [system panel](https://developer.apple.com/design/human-interface-guidelines/printing) supplies copies, page ranges, media quality, and driver settings. Recheck the paper and printable bounds. An [AppKit print operation](https://developer.apple.com/documentation/appkit/nsprintoperation) draws the PDF at actual size and offsets the drawing by the printer’s hardware origin. Saving a PDF preserves the approved page sizes directly. The [app sandbox](../Config/FrameReview.entitlements) enables the [Printing entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.print). The window reports successful handoff to macOS.

## What to borrow

| Reference | Useful precedent | Decision for the first version |
| --- | --- | --- |
| [Lightroom Classic layouts](https://helpx.adobe.com/lightroom-classic/desktop/print-photos/print-module-layouts-templates.html) and [job options](https://helpx.adobe.com/lightroom-classic/desktop/print-photos/print-job-options-settings.html) | Reusable layouts, per-image crop placement, repeated sizes, sharpening and ICC profiles. | Remember the last setup for each layout and make cropping explicit. Use driver-managed color. |
| [Camera Bits](https://docs.camerabits.com/support/solutions/articles/48001140998-printing-with-photo-mechanic) | Individual proofs, contact sheets, metadata labels, watermarks and a RAW or JPEG source choice. | Make a plain proof and a filename-labeled grid fast. |
| [Apple Photos](https://support.apple.com/en-ie/guide/photos/pht6e15dbdb/12.0/mac/27) | Selection goes straight to a preview, format choice and the Mac print panel. | Keep one familiar command and an optional inspector. |
| [Capture One](https://support.captureone.com/hc/en-us/articles/360002660598-Adjusting-the-layout-in-the-Print-dialog-box) and [Canon Professional Print & Layout](https://ij.manual.canon/ij/webmanual/ProfessionalPrintLayout/M/1.0/EN/PPL/ppl-402.html) | Capture One distinguishes keeping spacing from keeping cell size. Canon displays roll width and updates the preview as margins change. | Keep the relevant physical dimension stable in each layout and show it next to the result. |

## First implementation check

Prove one mixed sequence as a PDF, a 4 × 6 print, a multipage Letter contact sheet and a single continuous roll. Cross both strip directions with all three photo orientation choices, including an EXIF-rotated frame, a square and a panorama. Return to As shot and verify the original framing and order. Test a filtered Light Table selection, canceled printing, a missing original and printer changes. Check that every layout preserves the supplied sequence exactly. Compare the PDF and the print panel at 100%. On hardware, measure the first and last borders, check the gap after a center cut and separate any extra tear-off feed from the layout. Use a short proof before a long roll.
