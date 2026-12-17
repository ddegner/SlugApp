package struct ContainerAttribution {
    package var caption: String?
    package var creator: String?
    package var copyright: String?

    package init(caption: String? = nil, creator: String? = nil, copyright: String? = nil) {
        self.caption = caption
        self.creator = creator
        self.copyright = copyright
    }
}
