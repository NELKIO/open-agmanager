import AppKit

extension NSPasteboard {
    /// A hint to clipboard managers, not an access-control boundary.
    @MainActor func copyConcealed(_ value: String) {
        let item = NSPasteboardItem()
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        item.setString(value, forType: .string)
        clearContents()
        writeObjects([item])
    }
}
