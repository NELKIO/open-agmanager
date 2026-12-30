import AppKit

extension NSPasteboard {
    /// A hint to clipboard managers, not an access-control boundary.
    @MainActor func copyConcealed(_ value: String) -> Bool {
        let item = NSPasteboardItem()
        guard item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")),
              item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType")),
              item.setString(value, forType: .string) else { return false }
        _ = prepareForNewContents(with: .currentHostOnly)
        guard writeObjects([item]) else { return false }
        let writtenCount = changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) {
            guard self.changeCount == writtenCount else { return }
            _ = self.prepareForNewContents(with: .currentHostOnly)
        }
        return true
    }
}
