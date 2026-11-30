# Adobe XMPCore

The included legacy C++ XMPCore sources come from Adobe XMP Toolkit SDK
commit [7093513bd3caaad29da01db0f275d88a39d6bcc2](https://github.com/adobe/XMP-Toolkit-SDK/tree/7093513bd3caaad29da01db0f275d88a39d6bcc2).
See [LICENSE](LICENSE) for Adobe's terms. The upstream sources are used for
`MergeFromJPEG` and `PackageForJPEG`. The Frame Review C bridge and macOS Expat
forwarding header are local. The XMPFiles I/O layer and newer C++ DOM are
outside this integration.

`XMPCore_Impl.cpp` has one local change in `NormalizeLangArray`. It preserves
the independently authored translation when an alternate-text array contains
exactly two entries and one is `x-default`. The pinned Adobe code replaced
the translated entry with the default during both parsing and serialization.

XMPCore uses code derived from the RSA Data Security, Inc. MD5 Message-Digest
Algorithm to create Extended XMP identifiers. The distribution notices are
bundled in `FrameReviewCore` resources.
