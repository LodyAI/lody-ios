import UIKit

let owner = UIViewController()
let firstPage = UIViewController()
let secondPage = UIViewController()
let first = UIScrollView()
let second = UIScrollView()
owner.addChild(firstPage)
owner.addChild(secondPage)
owner.view.addSubview(firstPage.view)
owner.view.addSubview(secondPage.view)
firstPage.view.addSubview(first)
secondPage.view.addSubview(second)

func fade(_ scrollView: UIScrollView, _ edge: LodyEdgeFade.Edge) -> LodyEdgeFade? {
  scrollView.subviews.compactMap { $0 as? LodyEdgeFade }.first { $0.edge == edge }
}
func systemEdgesHidden(_ scrollView: UIScrollView) -> Bool {
  guard #available(iOS 26, *) else { return true }
  return scrollView.topEdgeEffect.isHidden && scrollView.bottomEdgeEffect.isHidden
}

LodyScrollEdges.navigation(first)
precondition(fade(first, .top)?.isHidden == false && fade(first, .bottom)?.isHidden == false,
  "Navigation content fades both edges")
precondition(systemEdgesHidden(first), "LodyEdgeFade replaces the system scroll edge effect")
LodyScrollEdges.grouped(second)
precondition(fade(second, .top)?.isHidden == false && fade(second, .bottom)?.isHidden == false)
LodyScrollEdges.navigation(first)
precondition(first.subviews.filter { $0 is LodyEdgeFade }.count == 2, "Reconfiguring must not stack fades")

let chat = UIScrollView()
LodyScrollEdges.chat(chat)
precondition(fade(chat, .top)?.isHidden == true && fade(chat, .bottom)?.isHidden == true,
  "The conversation page draws the transcript's edges itself")
precondition(systemEdgesHidden(chat))

let plain = UIScrollView()
LodyScrollEdges.bind(plain, to: UIViewController())
precondition(fade(plain, .top)?.isHidden == false && fade(plain, .bottom)?.isHidden == false && systemEdgesHidden(plain),
  "Binding an unconfigured scroll view gives it the default fades")
LodyScrollEdges.bind(chat, to: UIViewController())
precondition(fade(chat, .top)?.isHidden == true, "Binding keeps an existing edge configuration")
LodyScrollEdges.setEdgesHidden(first, top: true)
precondition(fade(first, .top)?.isHidden == true && fade(first, .bottom)?.isHidden == false)
LodyScrollEdges.setEdgesHidden(first, top: false)

func maskAlpha(_ mask: UIImage, row: Int) -> CGFloat {
  let cgImage = mask.cgImage!
  var pixel: [UInt8] = [0, 0, 0, 0]
  let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  context.draw(cgImage, in: CGRect(x: 0, y: row - cgImage.height + 1, width: 1, height: cgImage.height))
  return CGFloat(pixel[3]) / 255
}
let bottomMask = LodyEdgeFade.bottomMask
let bottomRows = bottomMask.cgImage!.height
precondition(maskAlpha(bottomMask, row: 0) < 0.02 && maskAlpha(bottomMask, row: bottomRows - 1) > 0.98,
  "The bottom fade must be clear at its top edge and solid at the bottom")
precondition(bottomMask.capInsets.bottom == 0 && bottomMask.capInsets.top == bottomMask.size.height - 1,
  "Taller bottom fades must stretch only the solid region, keeping the gradient height fixed")
let topMask = LodyEdgeFade.topMask
let topRows = topMask.cgImage!.height
precondition(maskAlpha(topMask, row: 0) > 0.98 && maskAlpha(topMask, row: topRows - 1) < 0.02,
  "The top fade must be solid under the bars and clear at its lower edge")
precondition(topMask.capInsets.top == 0 && topMask.capInsets.bottom == topMask.size.height - 1,
  "Taller top fades must stretch only the solid region, keeping the gradient height fixed")
precondition(!LodyEdgeFade(edge: .top).isUserInteractionEnabled && !LodyEdgeFade().isUserInteractionEnabled,
  "Fades must not intercept content touches")

// A child controller's registration alone is not the outer sheet's contract.
LodyScrollEdges.bind(first, to: firstPage)
LodyScrollEdges.bind(first, to: owner)
precondition(owner.contentScrollView(for: .top) === first)
precondition(owner.contentScrollView(for: .bottom) === first)

// Committing a page change publishes the newly visible list to the sheet.
LodyScrollEdges.bind(second, to: secondPage)
LodyScrollEdges.bind(second, to: owner)
LodyScrollEdges.unbind(first, from: owner)
precondition(owner.contentScrollView(for: .top) === second)
precondition(owner.contentScrollView(for: .bottom) === second,
  "Detaching an old page must not clear the current page's scroll owner")

// Unmounting releases the actual registered page, so a composer cannot retain it.
LodyScrollEdges.unbind(second, from: owner)
precondition(owner.contentScrollView(for: .top) !== second)
precondition(owner.contentScrollView(for: .bottom) !== second)
print("Scroll edges: unified fades, nested-page publication, replacement and guarded cleanup pass")
