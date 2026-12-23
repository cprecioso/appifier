// Moves files like Finder does, which tells the apps that have them open.
//
//     finder move <from> <to>
//     finder trash <file>        prints where it is now
import Foundation

let arguments = CommandLine.arguments, files = FileManager.default, coordinator = NSFileCoordinator()
let source = URL(filePath: arguments[2])
var failure: NSError?
if arguments[1] == "move" {
    let target = URL(filePath: arguments[3])
    coordinator.coordinate(writingItemAt: source, options: .forMoving, writingItemAt: target, options: .forReplacing, error: &failure) { source, target in
        coordinator.item(at: source, willMoveTo: target)
        try! files.moveItem(at: source, to: target)
        coordinator.item(at: source, didMoveTo: target)
    }
} else {
    coordinator.coordinate(writingItemAt: source, options: .forMoving, error: &failure) { source in
        var target: NSURL?
        try! files.trashItem(at: source, resultingItemURL: &target)
        coordinator.item(at: source, didMoveTo: target! as URL)
        print(target!.path!)
    }
}
if let failure { fatalError("\(failure)") }
