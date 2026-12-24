# Design principles

- Use native, accessible macOS SwiftUI and AppKit conventions. Preserve keyboard shortcuts, menu-bar access when the window or Dock icon is hidden, and system appearance across supported OS versions.
- Make the common update path calm: available actions obvious, status concise, details progressively disclosed. Avoid vendor implementation jargon in status labels and actions.
- Keep loading, empty, disabled, busy, confirmation, partial failure and recovery states legible. Never imply a click checks only if it can install or restart.
- Prefer existing pane layouts/components; use accessible labels and standard focus behavior. Verify narrow windows, light/dark appearance and current macOS availability guards in the development app.
- Use screenshots for layout evidence and real interactions for behavior; measure steps or time for usability improvements rather than adding decorative complexity.

Reference the current UI and [UI verification skill](../plugins/evergreen-macos-qa/skills/verify-evergreen-ui/SKILL.md).
