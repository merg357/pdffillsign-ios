import UIKit
import Capacitor

/// Bridge view controller for PDF Fill & Sign. Registers the app-local
/// PdfFillSignBridgePlugin plugin before the page loads.
class ViewController: CAPBridgeViewController {
    override func capacitorDidLoad() {
        bridge?.registerPluginInstance(PdfFillSignBridgePlugin())
    }
}
