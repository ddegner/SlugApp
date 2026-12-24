# IPTC and XMP field parity

**Historical comparison.** Coverage and gaps reflect the builds tested during this study. Some links point to local test files. See the [metadata specification](../design-reference.md#metadata) for current behavior.

Camera Bits version 2026.6 build 9175 exposes 73 data rows in **Customize Metadata (IPTC) Info** and 76 in **Customize Metadata (IPTC) Template**. Each dialog also lists 20 headings. Template presents **Date** in place of **Time and Date** and adds **Color Class**, **Rating**, and **Tag**. The field label can be renamed through Accessibility preferences. In the observed setup, **Job ID/Trans Ref** appeared as **Media Event ID**. The canonical field name and file property stay the same when the display label changes. The standard and Plus editions share the edit surfaces. Plus adds catalog browsing and filtering, which exposes a subset of these fields. [Native interface map](02-macos-interface-map.md) · [Camera Bits field map](https://docs.camerabits.com/support/solutions/articles/48001174616-metadata-iptc-template-map) · [Accessibility preferences](https://docs.camerabits.com/support/solutions/articles/48001146204) · [Plus Browse fields](https://docs.camerabits.com/support/solutions/articles/48001161050-controlling-the-metadata-fields-in-the-browse-panel)

The starting-build column records the first field audit. The current source adds grouped fields to Frame Details, Batch Template, and the Ingest job template. The same XMP patch goes through Copy Photos, manual and automatic Ingest, and embedding in eligible JPEG, DNG, Sony ARW, Canon CR3, and Nikon NEF files. Tests round-trip the complete field registry, including nested properties. They also cover older drafts and presets, explicit clears, and editing a label during a filtered keyboard review. The reference app verified the caption, accessibility descriptions, edited editorial date, review marks, and PLUS licensor on embedded-only JPEG copies. Individual cross-app verification of every field is still pending. [Verification](../verification.md) · [Field tests](../../Tests/FrameReviewCoreTests/IPTCFieldsTests.swift)

Each row uses a standard wire property where documented. The two vendor namespaces are marked separately. **Text** is a single literal. **Bag** is an unordered RDF array, **Seq** an ordered RDF array, and **Lang Alt** a language-indexed RDF alternative. The editor updates `x-default` and preserves other language alternatives. IIM references give dataset numbers for compatible legacy records. [IPTC standard and field types](https://iptc.org/std/photometadata/specification/IPTC-PhotoMetadata-2025.1.html) · [IPTC machine-readable reference](https://iptc.org/std/photometadata/specification/iptc-pmd-techreference_2025.1.json) · [Adobe Photoshop XMP namespace](https://developer.adobe.com/xmp/docs/xmp-namespaces/photoshop/)

## Content and event

| Reference field | XMP property and type | Legacy IPTC IIM | Slug: starting build |
| --- | --- | --- | --- |
| Description/Caption | `dc:description`, Lang Alt | `2:120` | Editable |
| Description Writers | `photoshop:CaptionWriter`, text. Multiple names share one XMP literal. | `2:122` | Pending |
| Headline | `photoshop:Headline`, text | `2:105` | Editable |
| Keywords | `dc:subject`, Bag of text | Repeated `2:25` | Flat keywords editable |
| Alt Text | `Iptc4xmpCore:AltTextAccessibility`, Lang Alt | | Pending |
| Extended Description | `Iptc4xmpCore:ExtDescrAccessibility`, Lang Alt | | Pending |
| Persons shown | `Iptc4xmpExt:PersonInImage`, Bag of text | | Pending |
| Featured Org. Name | `Iptc4xmpExt:OrganisationInImageName`, Bag of text | | Pending |
| Featured Org. Code | `Iptc4xmpExt:OrganisationInImageCode`, Bag of text | | Pending |
| IPTC Scene | `Iptc4xmpCore:Scene`, Bag of six-digit codes | | Pending |
| IPTC Subject Code | `Iptc4xmpCore:SubjectCode`, Bag of eight-digit codes | `2:12` has its own structured representation | In the XMP batch template, Set and Clear use `0x8002`. |
| Intellectual Genre | `Iptc4xmpCore:IntellectualGenre`, text | `2:04` has its own structured representation | Pending |
| Title/Object Name | `dc:title`, Lang Alt | `2:05` | Pending |
| Event | `Iptc4xmpExt:Event`, Lang Alt in the current IPTC standard | | Pending |
| Time and Date (Info), Date (Template) | `photoshop:DateCreated`, date or date/time with precision and timezone preserved | `2:55` date, `2:60` time | Pending |
| City | `photoshop:City`, text | `2:90` | Pending |
| Location | `Iptc4xmpCore:Location`, text | `2:92` | Pending |
| State/Province | `photoshop:State`, text | `2:95` | Pending |
| Country | `photoshop:Country`, text | `2:101` | Pending |
| ISO Country Code | `Iptc4xmpCore:CountryCode`, text code | `2:100` | Pending |
| Location Created | `Iptc4xmpExt:LocationCreated`, Bag of location structures. IPTC recommends a single editor row. | | Pending |
| Location Shown | `Iptc4xmpExt:LocationShown`, Bag of location structures | | Pending |

Keep legacy City, Location, State/Province, Country, and ISO Country Code independent from the two structured locations. A location structure contains `Iptc4xmpExt:Sublocation`, `City`, `ProvinceState`, `CountryName`, `CountryCode`, and `WorldRegion` as text and `LocationId` as a Bag of URI identifiers. The standard also defines `LocationName` as Lang Alt and EXIF-namespace latitude, longitude, altitude, and altitude reference within the same structure. The installed app’s nested editor determines which of those children it exposes. Preserve any existing additional children. IPTC Date Created describes the image’s editorial date and can differ from EXIF capture time. [IPTC location structures and Date Created](https://iptc.org/std/photometadata/specification/IPTC-PhotoMetadata-2025.1.html) · [Camera Bits build 9175 date fix](https://forums.camerabits.com/index.php?topic=17231.0)

## Rights, creator and contact

| Reference field | XMP property and type | Legacy IPTC IIM | Slug: starting build |
| --- | --- | --- | --- |
| Creator/Photographer | `dc:creator`, Seq of names | Repeated `2:80` | First creator editable |
| Creator's Identity | `photomechanic:CreatorIdentity`, Seq of text | | Pending |
| Creator's Job Title | `photoshop:AuthorsPosition`, text | `2:85` | Pending |
| Credit | `photoshop:Credit`, text | `2:110` | Editable |
| Source | `photoshop:Source`, text | `2:115` | Pending |
| Copyright | `dc:rights`, Lang Alt | `2:116` | Editable |
| Copyright URL | `xmpRights:WebStatement`, URL | | Pending |
| Rights Usage Terms | `xmpRights:UsageTerms`, Lang Alt | | Pending |
| Contact Address | `Iptc4xmpCore:CreatorContactInfo/CiAdrExtadr`, text | | Pending |
| Contact City | `Iptc4xmpCore:CreatorContactInfo/CiAdrCity`, text | | Pending |
| Contact State | `Iptc4xmpCore:CreatorContactInfo/CiAdrRegion`, text | | Pending |
| Contact Zip | `Iptc4xmpCore:CreatorContactInfo/CiAdrPcode`, text | | Pending |
| Contact Country | `Iptc4xmpCore:CreatorContactInfo/CiAdrCtry`, text | | Pending |
| Contact Emails | `Iptc4xmpCore:CreatorContactInfo/CiEmailWork`, text | | Pending |
| Contact Phones | `Iptc4xmpCore:CreatorContactInfo/CiTelWork`, text | | Pending |
| Contact Web URLs | `Iptc4xmpCore:CreatorContactInfo/CiUrlWork`, text | | Pending |

The contact properties share one XMP resource. Multiple emails, telephone numbers, or web addresses use a single literal per field in XMP. Legacy `2:118` is a general Contact dataset with no field-by-field equivalent for this resource. Keep **Creator's Identity**, the ordered **Creator/Photographer** names, and the PLUS **Image Creators** records separate. [IPTC Creator and Contact Info](https://iptc.org/std/photometadata/specification/IPTC-PhotoMetadata-2025.1.html) · [ExifTool Camera Bits format definitions](https://exiftool.org/TagNames/PhotoMechanic.html)

## Status and review

| Reference field | XMP property and type | Legacy IPTC IIM | Slug: starting build |
| --- | --- | --- | --- |
| Job ID/Trans Ref | `photoshop:TransmissionReference`, text | `2:103` | Pending |
| Special Instructions | `photoshop:Instructions`, text | `2:40` | Pending |
| Edit Status | `photomechanic:EditStatus`, text | `2:07` | Pending |
| Category | `photoshop:Category`, text | `2:15` | Pending |
| Supp Cat 1 | First displayed value in `photoshop:SupplementalCategories`, Bag of text | Repeated `2:20` | Pending |
| Supp Cat 2 | Second displayed value in the same Bag | Repeated `2:20` | Pending |
| Supp Cat 3 | Third displayed value in the same Bag | Repeated `2:20` | Pending |
| Urgency | `photoshop:Urgency`, integer | `2:10` | Pending |
| Label | `xmp:Label`, text | | Review |
| Color Class (Template) | `photomechanic:ColorClass`, integer `0…8`. The reference app can synchronize it with XMP Label or IPTC Urgency according to preferences. | `2:10` only under Urgency synchronization | Eight classes and clear available through portable Label. Native class value pending. |
| Rating (Template) | `xmp:Rating`, numeric. The reference app’s regular review controls use zero through five stars. | | Review |
| Tag (Template) | `photomechanic:Tagged`, boolean | | Local Pick available. Portable XMP Tag pending. |

Category, Supplemental Categories, and Urgency remain part of the reference app’s legacy editorial workflows. Preserve these properties through edits to the portable Label. Where three supplemental category controls represent views into one Bag, preserve any later members from other editors. `photomechanic` identifies `http://ns.camerabits.com/photomechanic/1.0/`. Other Camera Bits values such as `Prefs`, `PMVersion`, and historical `CountryCode` and `TimeCreated` can occur in written files. A native write fixture is needed to identify which compatibility aliases this build updates. [Adobe Photoshop XMP namespace](https://developer.adobe.com/xmp/docs/xmp-namespaces/photoshop/) · [Camera Bits ratings and color classes](https://docs.camerabits.com/support/solutions/articles/48000223643-star-ratings-color-classes-between-software) · [ExifTool Camera Bits wire registry](https://exiftool.org/TagNames/PhotoMechanic.html)

## Getty Images

The installed Info field registry includes the Getty Images fields alongside the standard fields. Their namespace is `http://xmp.gettyimages.com/gift/1.0/`, generally serialized with `GettyImagesGIFT`. A local display label called Media Event ID on the Job ID/Trans Ref row gives no evidence that the app writes a second Getty property. [Camera Bits Getty variables](https://docs.camerabits.com/support/solutions/articles/48000358438-list-of-photo-mechanic-variables) · [ExifTool Getty XMP code](https://github.com/exiftool/exiftool/blob/master/lib/Image/ExifTool/XMP2.pl)

| Reference field | Getty property and type | Slug: starting build |
| --- | --- | --- |
| Personality | `Personality`, Bag of text | Pending |
| Routing Destinations | `RoutingDestinations`, Bag of text | Pending |
| Routing Exclusions | `RoutingExclusions`, Bag of text | Pending |
| Image Rank | `ImageRank`, text | Pending |
| Composition | `Composition`, text | Pending |
| Call for Image | `CallForImage`, text | Pending |
| Exclusive Coverage | `ExclusiveCoverage`, text | Pending |

## Releases, licensing and media

| Reference field | XMP property and type | Slug: starting build |
| --- | --- | --- |
| Model Ages | `Iptc4xmpExt:ModelAge`, Bag of integers | Pending |
| Additional Model Info | `Iptc4xmpExt:AddlModelInfo`, text | Pending |
| Model Age Disclosure | `plus:MinorModelAgeDisclosure`, controlled URI | Pending |
| Model Release Status | `plus:ModelReleaseStatus`, controlled URI | Pending |
| Model Release IDs | `plus:ModelReleaseID`, Bag of text | Pending |
| Property Release Status | `plus:PropertyReleaseStatus`, controlled URI | Pending |
| Property Release IDs | `plus:PropertyReleaseID`, Bag of text | Pending |
| Artwork or Object | `Iptc4xmpExt:ArtworkOrObject`, Bag of artwork structures | In the XMP batch template, Set, Append, and Clear use `0x8024`. |
| Image Creators | `plus:ImageCreator`, Seq of creator structures | Pending |
| Copyright Owners | `plus:CopyrightOwner`, Seq of owner structures | Pending |
| Image Supplier Name | `plus:ImageSupplier`, Seq of supplier structures containing `plus:ImageSupplierName` | Pending |
| Image Supplier ID | Same supplier structure containing `plus:ImageSupplierID` | Pending |
| Supplier's Image ID | `plus:ImageSupplierImageID`, text | Pending |
| Image Registry Entries | `Iptc4xmpExt:RegistryId`, Bag of paired registry structures | Pending |
| Licensors | `plus:Licensor`, ordered structures | Editable in Frame Details and native templates. Literal Replace, Append, and Clear exchange with the reference app as field `0x801b`. |
| Max. Image Dimensions | `Iptc4xmpExt:MaxAvailWidth` and `MaxAvailHeight`, integers | Pending |
| Digital Source Type | `Iptc4xmpExt:DigitalSourceType`, IPTC controlled URI | Pending |
| Data Mining | `plus:DataMining`, PLUS controlled URI | In the XMP batch template, Set uses `0x8033`. The checked Unspecified choice writes its own URI. |
| Other Constraints | `plus:OtherConstraints`, Lang Alt | Pending |

The PLUS entities have separate names and identifiers. Image Creators use `ImageCreatorName` and `ImageCreatorID`. Copyright Owners use `CopyrightOwnerName` and `CopyrightOwnerID`. The IPTC schema caps each at three rows and the supplier at one. Registry rows pair the nonempty `Iptc4xmpExt:RegOrgId` and `RegItemId`. The standard allows an additional `RegEntryRole`. [IPTC field and registry definitions](https://iptc.org/std/photometadata/specification/IPTC-PhotoMetadata-2025.1.html) · [PLUS XMP field definitions](https://ns.useplus.org/LDF/ldf-XMPSpecification)

The PLUS specification serializes `plus:Licensor` as a Seq while the IPTC summary describes a Bag. Confirm what the reference app emits and accept both forms when reading existing media. The PLUS child fields are `LicensorID`, `LicensorName`, `LicensorStreetAddress`, `LicensorExtendedAddress`, `LicensorCity`, `LicensorRegion`, `LicensorPostalCode`, `LicensorCountry`, `LicensorTelephoneType1`, `LicensorTelephone1`, `LicensorTelephoneType2`, `LicensorTelephone2`, `LicensorEmail`, and `LicensorURL`. Store phone types as controlled URIs and phone numbers as text. IPTC specifies up to three licensors. [PLUS Licensor structure](https://ns.useplus.org/LDF/ldf-XMPSpecification) · [IPTC Licensor property](https://iptc.org/std/photometadata/specification/IPTC-PhotoMetadata-2025.1.html#licensor)

### Artwork or Object child properties

The table contains the IPTC wire schema for each artwork row. The reference app’s Info export included all 17 artwork properties in the IPTC reference image. In the signed Slug: editor, changed the artwork title and saved a month-only date. ExifTool and an individual Info export from the reference app from the embedded-only JPEG both retained the two edits and all 15 other properties. The JPEG kept its photo-level editorial date and every byte outside the existing standard XMP segment. A separate native Template test verified whole-list replacement, checked blank, and Append. [Native readback](../../Build/Benchmarks/iptc-artwork-2026-11-26/cross-app-readback.json) [IPTC Artwork or Object structure](https://iptc.org/std/photometadata/specification/IPTC-PhotoMetadata-2025.1.html) · [Camera Bits catalog field reference](https://docs.camerabits.com/support/solutions/articles/48001252543--legacy-searchable-fields)

| Meaning | `Iptc4xmpExt` child | Type |
| --- | --- | --- |
| Title | `AOTitle` | Lang Alt |
| Date Created | `AODateCreated` | Date with permitted reduced precision |
| Circa Date Created | `AOCircaDateCreated` | Text |
| Creator | `AOCreator` | Seq of names |
| Creator ID | `AOCreatorId` | Seq of URIs |
| Content Description | `AOContentDescription` | Lang Alt |
| Contribution Description | `AOContributionDescription` | Lang Alt |
| Physical Description | `AOPhysicalDescription` | Lang Alt |
| Copyright Notice | `AOCopyrightNotice` | Text |
| Current Copyright Owner Name | `AOCurrentCopyrightOwnerName` | Text |
| Current Copyright Owner ID | `AOCurrentCopyrightOwnerId` | URI |
| Current Licensor Name | `AOCurrentLicensorName` | Text |
| Current Licensor ID | `AOCurrentLicensorId` | URI |
| Source | `AOSource` | Text |
| Source Inventory Number | `AOSourceInvNo` | Text |
| Source Inventory URL | `AOSourceInvURL` | URL |
| Style Period | `AOStylePeriod` | Bag of text |

## Metadata storage and template workflows

| Workflow | Reference defaults and options | Slug: write policy and next coverage |
| --- | --- | --- |
| JPEG, TIFF and PSD | Embeds XMP and legacy IPTC IIM by default. The preference controls whether to add IIM. The reference app also updates existing writable IIM when configured to add XMP alone. A synthetic JPEG edit wrote the caption to both embedded records and preserved the compressed scan. [IPTC/XMP preferences](https://docs.camerabits.com/support/solutions/articles/48001146198-iptc-xmp-preferences) · [Native JPEG byte comparison](../../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/README.md#two-way-native-check) | Frame Details and Batch Template save to a per-capture XMP sidecar. Explicit JPEG embed adds or updates standard APP1 XMP and reconciles supported fields in existing Photoshop IIM resources. The writer verifies the compressed scans and all bytes outside edited segments. TIFF and PSD embedding need their own verified container writers. [JPEG writer](../../Sources/FrameReviewCore/JPEGXMP.swift) |
| DNG and proprietary RAW | The format table lists DNG for embedded metadata and most other RAW for sidecars by default. Eligible TIFF-based RAW, including ARW, CR2 and NEF, can also embed XMP alone or XMP with IIM after enabling RAW modification. Sidecar creation can be retained with embedding or turned off. Camera Bits lists CR3 and RAF as sidecar-only. [IPTC/XMP preferences](https://docs.camerabits.com/support/solutions/articles/48001146198-iptc-xmp-preferences) · [Format table](https://docs.camerabits.com/support/solutions/articles/48001252642-supported-file-formats) | Ordinary saves use XMP sidecars. Explicit embedding is available for eligible classic DNG, verified Sony ARW layouts, and verified Canon EOS R and EOS R6 Mark III CR3 layouts, and verified Nikon NEFs with an existing writable packet. Each additional layout needs independent checks of pixels, thumbnails, MakerNotes, container integrity, and reader compatibility. [Sony verification](../../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/sony-expanded-arw/production-verification.json) · [Canon verification](../../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/canon-cr3-licensors/production-embed.json) |
| RAW+JPEG pairs and conflicts | Pair viewing can choose the member supplying metadata. **Update IPTC/XMP** uses the configured read and write policies and can reconcile RAW from JPEG or JPEG from RAW. [IPTC/XMP preferences](https://docs.camerabits.com/support/solutions/articles/48001146198-iptc-xmp-preferences) · [Tools menu](https://docs.camerabits.com/support/solutions/articles/48001281093-tools-menu) | Slug: groups companions into a capture and overlays explicit sidecar fields on the primary image’s metadata. Its Review commands embed saved edits into eligible members when explicitly requested. Test disagreement among the pair, embedded records and sidecar before adding bulk bidirectional synchronization. [Capture grouping](../../Sources/FrameReviewCore/PhotoLibrary.swift) · [Field overlay](../../Sources/FrameReviewApp/WorkspaceMetadata.swift) |
| Save, load and apply a template | Template snapshots live in the app. Saving or loading a standalone `.XMP` shares template values with apply and merge choices. An unchecked field can carry a saved value without applying it. Template actions are available for selection, Ingest, copying and other workflows. Native single-photo **Metadata (IPTC) Info → Save** produces an XMP export without the template apply mask. [Template guide](https://docs.camerabits.com/support/solutions/articles/48000207623-using-the-metadata-iptc-template) · [Native Info export](../../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/photo-mechanic-info-export.xmp) | Import stages an allowlisted operation set. A checked empty literal clears supported fields. A dormant value leaves the photo alone. Apply acts on the confirmed Batch selection, and Copy Photos and Ingest apply to destination sidecars. Authored flat keywords split at commas into separate XMP items. Active variables, code replacements and unsupported operations can still block importing complete public templates. [Template codec](../../../Sources/FrameReviewMetadata/PhotoMechanicTemplate.swift) |

Use one field-level patch across these paths. Preserve unknown XMP, language alternatives and unrelated records. Resolve template operations against each photo’s metadata before writing. Stage and hash the result on writable APFS, recheck file and sidecar revisions before publication, and verify the displaced and published revisions. Keep a write operation for each validated layout so a new container’s rules stay within its own writer. [XMP patch and publication](../../Sources/FrameReviewCore/XMPStore.swift) · [Implementation gates](../implementation-plan.md#release-gates)

## Native Date modes and template masks

The active Date flag is `0x237`. The scratch JPEGs used distinct editorial, EXIF and APFS birth times so the output identified which source the reference app selected. Readback used ExifTool’s `ExifIFD` group for physical capture metadata. Its composite date can be derived from editorial values. [Native JPEG and template readback](../../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/native-date-and-rights-masks.json) · [Slug: Capture Time verification](../../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/capture-time-template/README.md)

| `ApplyDateType` | Reference app on the scratch JPEGs | Slug: policy |
| --- | --- | --- |
| `0`, fixed Date | Replaced the calendar day and kept the existing editorial clock and offset. Without an editorial clock, fixed `2009-07-08` produced `2009-07-08T00:14:56.0023+05:45` from EXIF and `2009-07-08T03:04:05-05:00` from APFS birth time on the file without EXIF. | Template import, export, Batch, Copy Photos and Ingest support a literal Fixed Date. Prefer the available editorial clock, then the original physical EXIF clock, then the filesystem creation clock. Keep editorial and EXIF fractions and offsets when recorded. Filesystem creation clocks use whole seconds and the offset at the original instant. Use a date-only value if the file has no readable clock. A resumed transfer uses its recorded creation clock. [Journal readback across time zones](../../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/fixed-date/journal-timezone.json) |
| `1`, Today | Used the current system calendar day and kept the existing editorial clock and offset, including on the JPEG with a different EXIF clock. It ignored the stale date literal carried in the mode 1 fixture. [Camera Bits IPTC/XMP preferences](https://docs.camerabits.com/support/solutions/articles/48001146198-iptc-xmp-preferences) | Today stays dynamic through template import, export, and storage. Batch snapshots the local day when applied. Copy Photos and Ingest snapshot it for their previews and keep that day on resume. The resolver uses Slug:’s Fixed Date clock rules. The native mode 1 probe covered frames with existing editorial time. Slug: tests cover its clock fallback. |
| `2`, Capture Time | Used physical EXIF first and kept its fraction and offset. With no EXIF, it retained the existing editorial date and clock. With neither, it used the APFS birth date and time, `2001-01-02T03:04:05-05:00` in the scratch fixture. | Uses the physical EXIF date, fraction and offset in supported JPEG, classic TIFF, HEIF, and Canon CR3 layouts. A missing physical clock leaves Date Created unchanged. A missing EXIF offset stays unspecified. |

Slug:’s template codec now uses native Apply flags for Contact Email (`0x800a`), Contact Phone (`0x800b`), Image Creators (`0x8019`) and Copyright Owners (`0x801a`). Native template apply verified that Image Creators writes `plus:ImageCreator`. Contact Address (`0x8005`) and Websites (`0x800c`) also apply independently inside `CreatorContactInfo`. Complete public templates with active variables still require variable handling. [Native flag evidence](../../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/native-date-and-rights-masks.json) · [Template field map](../../../Sources/FrameReviewMetadata/PhotoMechanicTemplate.swift)

Three isolated reference app exports identify Contact City (`0x8006`), State or Province (`0x8007`), and Postal Code (`0x8008`). Comparing the archived native exports with Seibert’s starter associates Rights Usage Terms with `0x8004` and Copyright URL with `0x800d`. Copyright URL imports a native literal or an unqualified `rdf:resource` and exports a literal. Slug: imports and round-trips the full public starter template, including Fixed Date. Tests check independent apply and clear behavior and preservation of the photo location, unselected contact fields, and alternate-language rights text. [Seibert starter template](https://carlseibert.com/import-and-export-metadata-templates/) · [Native comparison and ExifTool readback](../../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/contact-rights/verification.json)

### Creator Identity and Supplemental Categories

Camera Bits version 2026.6 exports Creator Identity as an ordered `photomechanic:CreatorIdentity` sequence under apply flag `0x802f`. A checked blank carries one empty sequence item. Append uses the same flag in FieldsToMerge. On a JPEG with identities A, B, B, appending B, C produced A, B, C. Slug: imports and exports these operations, retains first-occurrence order, and keeps Creator Identity independent of the byline and PLUS Image Creators. Previously accepted Copy and Ingest journals retain their previous writer behavior. [Native templates and readback](../../Build/Benchmarks/native-creator-identity-2026-11-26/native-verification.json)

The reference app uses apply flags `0x1214`, `0x2214`, and `0x3214` for Supplemental Category positions 1 through 3. The template Bag carries positions through the last checked slot. A checked blank is an empty item. An unchecked earlier position carries a single space and its flag is absent. Slug: imports and exports the numbered edits. The template editor’s Numbered Slots checkbox switches between whole-list and positional editing. A mode switch leaves both drafts available and requires a separate check before applying either.

A Set fills missing earlier positions with a single space. Clearing an absent position leaves the list unchanged. A checked Clear within the list leaves a one-space placeholder when a later position remains. Applying these operations in the reference app preserved unchecked entries within the first three and dropped a fourth entry on the test JPEGs. Slug: preserves later entries, and keeps complete-list editing available in its own metadata editor. The explicit JPEG embed command carries the spaces through XMP and an existing IPTC-IIM category dataset. [Native templates and Set/Clear readback](../../Build/Benchmarks/supplemental-category-slots-2026-11-26/native-verification.json) · [Camera Bits field reference](https://docs.camerabits.com/support/solutions/articles/48001174616-metadata-iptc-template-map)

### Subject Codes, Artwork or Object, and Data Mining

Camera Bits version 2026.6 wrote two checked Subject Codes to standard XMP and legacy IPTC on a disposable JPEG. The checked blank removed the seeded XMP codes. The resulting JPEG also had no legacy Subject Reference. Artwork or Object uses a Bag of nested RDF descriptions with literal attributes and child lists. A checked blank carries one empty record and clears the existing photo records. Append uses `0x8024` in both the apply and merge masks. It retained the existing record and added the new one. Subject Codes and Data Mining kept their original values during that Append.

The Data Mining template stores a literal PLUS URI. The checked Unspecified choice wrote `DMI-UNSPECIFIED` into the JPEG. Slug: carries this explicit value through import and export. Its own Clear action still removes Data Mining from a photo. An XMP template export reports that removal as unsupported, since the reference app’s Unspecified choice would write a value. The original caption and JPEG image data stayed the same in all three tests. [Native exports and JPEG readback](../../Build/Benchmarks/template-field-wire-2026-11-27) · [Camera Bits field map](https://docs.camerabits.com/support/solutions/articles/48001174616-metadata-iptc-template-map)

### Remaining standalone template mappings

The current codec has no standalone XMP template mapping for these 22 editable registry entries. The list counts Slug: fields. For example, its single Image Supplier record represents two reference rows.

| Area | Fields to verify in native templates |
| --- | --- |
| Editorial taxonomy | IPTC Scene Codes |
| Models and properties | Model Ages, Additional Model Information, Minor Model Age Disclosure, Model Release Status and IDs, and Property Release Status and IDs |
| Rights | Other Constraints |
| Licensing and media | Image Supplier, Supplier’s Image ID, Image Registry Entries, Digital Source Type, and maximum available width and height |
| Getty | Personality, Routing Destinations, Routing Exclusions, Image Rank, Composition, Call for Image, and Exclusive Coverage |

Verify the mask and wire format against a native Template export. Use a disposable photo to distinguish a checked blank, an unchecked value, and any merge setting. [Codec map](../../../Sources/FrameReviewMetadata/PhotoMechanicTemplate.swift) · [Camera Bits template field map](https://docs.camerabits.com/support/solutions/articles/48001174616-metadata-iptc-template-map)

## Imported template variables

The public sports-ingest template imports and exports with `{city}`, `{country}`, `{evnt}`, `{loc}`, `{day0}`, `{mn0}`, and `{yr4}` intact. Slug: expands these variables and their supported aliases in Caption, Headline, Copyright, and Special Instructions. It also expands State or Province, editorial date components, the local short capture date, and the original filename without its extension. An active literal or clear in the same template takes precedence over the source sidecar and embedded values. Place fields without values substitute empty text. Values inserted from the photo and existing caption are literal. [Published sports template](https://www.photographie-sportive.com/importer-les-photos-avec-photo-mechanic/) · [Camera Bits variable list](https://docs.camerabits.com/support/solutions/articles/48000358438-list-of-photo-mechanic-variables) · [Camera Bits application order](https://home.camerabits.com/fun-fact-about-photo-mechanic-variables/)

Capture date variables use physical EXIF in supported JPEG, classic TIFF, HEIF, AVIF, and Canon CR3 layouts, with the source file creation day as the fallback. Editorial variables use the result of an active Date Created action, stored sidecar or embedded IPTC date, or the photo's capture or creation day when no editorial date is stored. Slug: uses English names for editorial months. Copy Photos and Ingest save the fallback day and formatted short date shown in the preview. Supported variables accept a numeric start index, an optional length, and optional uppercase, lowercase, or proper case conversion. A negative index counts from the end. A negative length trims characters from the end. For example, `{filenamebase:0,3:UC}` takes and uppercases the first three characters of the source filename stem. Camera Bits version 2026.6 expands `{city:UC}` without changing its case. Slug: preserves that result. Unknown variables and code replacements still produce a field-specific diagnostic, including the additional expressions in the Boyd’s Station template. [Native date and case proof](../../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/editorial-variables/native-comparison.json) · [Camera Bits modifier syntax](https://docs.camerabits.com/support/solutions/articles/48001077381-variable-substring-extraction)

## Workflow and verification requirements

- **Current editor.** The registry covers the data represented by the reference app’s 76 Template rows, treating supplemental categories as one list, supplier name and ID as one record, and dimensions as separate numbers. Slug: also exposes hierarchical keywords. The reference app’s portable Color Class and Tag have separate controls from XMP Label and Slug:’s local Pick. The expanded template fields offer Leave As Is, Set, and Clear. Batch and Ingest templates can set XMP Label and Rating. Model age disclosure, model and property release status, data mining and digital source type offer IPTC or PLUS vocabulary choices, with an exact custom URI when needed. [PLUS XMP reference](https://ns.useplus.org/LDF/ldf-XMPSpecification) · [IPTC Digital Source Type](https://cv.iptc.org/newscodes/digitalsourcetype)
- **JPEG compatibility.** A JPEG embed synchronizes supported authored fields in existing Photoshop IIM resources, including caption, keywords, editorial date and time, IPTC-owned subject references, and intellectual genre. Slug: reads those last three directly from JPEG metadata when standard XMP lacks the field. On a legacy-only JPEG, ImageIO reported EXIF capture time in place of the physical editorial date. ExifTool and the separate byte verifier confirmed the corrected dates, subject references, genre, and digest, and verified identical compressed scans and unrelated records. [Reproduction and verification](../../Build/Benchmarks/iptc-legacy-2026-11-25/README.md) · [IPTC legacy mappings](https://iptc.org/std/photometadata/specification/IPTC-PhotoMetadata-2025.1.html)
- **Editorial date precision.** Partial dates use the legacy zero placeholders for unknown day or month. XMP keeps subsecond precision while the legacy record uses whole seconds. Adding a clock to an existing date can write the legacy time if the clock includes a UTC offset. The writer requires an offset before replacing an existing legacy time. [IPTC date and time definitions](https://iptc.org/std/photometadata/specification/IPTC-PhotoMetadata-2025.1.html#date-created)
- **Description Writers.** XMP stores one text property, while legacy JPEG IPTC can store repeated Writer/Editor datasets of up to 32 bytes each. Enter semicolons to separate names. Slug: preserves commas within a name and the exact XMP text, writes separate legacy values, and reads repeated physical datasets when XMP has no value. [Native and ExifTool readback](../../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/jpeg-description-writers.json) · [Camera Bits repeating field preferences](https://docs.camerabits.com/support/solutions/articles/48001146198-iptc-xmp-preferences)
- **Single frame and batch.** Caption, Headline, Keywords, Creator, Credit, and Copyright offer independent Leave As Is, Replace, or Clear controls. Caption also offers Prefix and Append. The caption joins exactly as entered, with embedded IPTC/XMP as the starting value when the sidecar omits the caption. Keywords also support Append. The same actions reach Batch Template, Copy Photos, and Ingest. The reference fixture confirmed verbatim caption joining, list append, and explicit empties. [Camera Bits template guide](https://docs.camerabits.com/support/solutions/articles/48000207623-using-the-metadata-iptc-template) · [Native test](../../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/README.md)
- **Review marks and advanced template fields.** Rating, Color Class, and Tag each have an independent Apply flag and literal value. Zero is an explicit Unrated, Unclassified, or Untagged operation when the corresponding flag is on. These controls are separate from XMP Label and local Pick. Caption Writer and Persons Shown support Append. Template interchange also handles Location Created and Locations Shown, featured organization names and codes, Event, Intellectual Genre, Contact Country, and Extended Description. Structured imports refuse unknown members before any edit is armed. Remaining interchange cases include other structured fields, variables, date and reverse geocoding modes, and extended merge operations. [Native mark application](../../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/photo-mechanic-advanced-native-apply.json) · [Camera Bits template guide](https://docs.camerabits.com/support/solutions/articles/48000207623-using-the-metadata-iptc-template)

- **Rating precision and Camera Bits marks.** Valid fractional ratings retain their text when an unrelated field changes. The five-star controls author whole ratings. Explicit embedding also transfers the exact text of a valid fractional rating from a sidecar. The tested reference build read explicit XMP rating, tag, and color class when legacy Camera Bits packed values disagreed. Older readers and other preference combinations need separate tests. [IPTC rating definition](https://iptc.org/std/photometadata/specification/IPTC-PhotoMetadata-2025.1.html#image-rating) · [Native mark comparison](../../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/README.md)
- **Keyword forms.** Slug: can edit flat `dc:subject` and `lr:hierarchicalSubject` independently. The reference app uses the same apply flag for both fields. On a copied JPEG, Replace removed the existing hierarchy when the template omitted it and when the template supplied an empty hierarchy. Slug: imports both replacement actions and requires an explicit Replace or Clear on each keyword field before exporting that operation. Append retains both existing lists. Slug: applies explicitly supplied lists, and the reference app can expand hierarchy into flat keywords according to its preferences. Reverse geocoding populates specific location fields. GPS coordinates and capture-time adjustment have separate tools and file fields. [Native keyword comparison](../../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/keyword-hierarchy-native-apply.json) · [IPTC/XMP preferences](https://docs.camerabits.com/support/solutions/articles/48001146198) · [GPS menu tools](https://docs.camerabits.com/support/solutions/articles/48001282950-image-menu)
- **Sony ARW embedding.** The writer appends the new XMP and updates only the existing TIFF tag’s length and pointer. The first TIFF directory, sensor data, JPEG previews, and MakerNote stay at their original offsets. The reference app displayed the embedded caption and stars from a sidecar-free α7 III copy. Slug: and ExifTool verified embedded metadata across the supported Sony models, and the production preview and LibRaw sensor pixel digests matched the originals. [α7 III layout proof](../../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/sony-a7iii-shipping-arw.md) · [Expanded Sony verification](../../Build/Benchmarks/iptc-native-roundtrip-2026-11-25/sony-expanded-arw/production-verification.json)
- **Wire proof.** For each row, author a unique nonempty value in a disposable file in the reference app, inspect raw `-XMP -b` and grouped `exiftool -G1 -a -s -struct` output, read and change it in Slug:, then reopen it in the reference app. Test field-level clear, empty versus missing, mixed templates, multiple structure entries, Unicode and IIM byte limits, older scalar forms, a RAW+JPEG+XMP capture, and a reader that prefers legacy IIM. Compare decoded pixels and untouched resource bytes before and after an embed. Measure the field dialog separately from Contact Sheet and Preview startup. [Slug: implementation gates](../implementation-plan.md#release-gates)
