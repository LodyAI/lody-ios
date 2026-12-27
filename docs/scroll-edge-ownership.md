# Scroll edge ownership

LodyKit owns scroll edge policy. Native UIKit scroll views receive their styles
directly from `LodyScrollEdges`.

- Navigation content: soft top and bottom.
- Native chat transcript: soft top, hidden bottom.
- Native grouped lists: soft top and bottom, preserving their current appearance.
- A floating composer on new-session sheets explicitly configures its
  target scroll view's bottom as soft whenever it attaches.
- UIKit still owns material rendering, keyboard geometry and edge shape.

Verify a fresh native binary with offline chat and composer scenes in light/dark,
with content under the input and the keyboard raised. A successful build or a
style property alone does not establish visual correctness.

## Page and sheet audit

| Host                     | Coverage / change                                                                                                                                                    |
| ------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Native grouped lists     | Settings, pickers, projects, files, activity, model options and creation forms configure their own UICollectionView. Late binding notifies sibling composers.        |
| Paged creation forms     | LodyPagedList publishes the visible child's scroll view to the outer sheet on attachment and completed page changes. Cleanup only removes the matching registration. |
| Code / Markdown files    | `FileContentController` binds the active document scroll view.                                                                                                       |
| Full Diff                | `FileDiffController` attaches its floating toolbar to the native document list; the toolbar hides the system bottom edge and draws its own fade.                     |
| Photo selection          | The native grid owns its edge configuration; its floating confirmation button binds only while a selection exists.                                                   |
| iPad / native prototypes | Sidebars use native ownership. Native prototype controllers register both vertical edges.                                                                            |

Horizontal code/table scrolls, attachment strips, input text scrolling, image zoom,
inline mention suggestions and context previews do not own page navigation chrome.
They are intentionally excluded from page-level scroll registration. Offscreen
runtime WebViews are also excluded.

Use the `create-composer-resize` UIKit smoke for keyboard and header clearance.

### Historical audit results

- Signed Debug and Release Simulator builds pass on iOS 27. The final `pnpm check`,
  `pnpm bundle`, and `git diff --check` pass.
- Native `scroll-edges` and `composer` checks pass, including guarded page cleanup
  and photo-grid registration with no confirmation occlusion before selection.
- `scroll-edge-pages` passes in light and dark mode. Visual inspection confirms
  progressive soft blur beneath the composer after switching pages and scrolling;
  keyboard and return-page captures are retained in `.artifacts/scroll-edge-audit-pages/`.
- `onboarding` passes in both appearances, in `.artifacts/scroll-edge-audit-onboarding/`.
- `scroll-edge-diff` passes in both appearances after waiting for the real document
  completion event. Visual review confirms progressive blur beneath the native toolbar
  in Unified and Split modes. Evidence: `.artifacts/scroll-edge-diff-completion/`.
- The extended `settings` case is not fully passing. The light run reaches machine
  edit/save, then remains on the machine page after its return swipe. Evidence is
  retained in `.artifacts/scroll-edge-audit-settings/`; this is not full settings acceptance.

Native mock file/settings fixtures activate under `--ui-verify` in Debug and
Release fixture builds. A production TestFlight launch never passes that argument.
