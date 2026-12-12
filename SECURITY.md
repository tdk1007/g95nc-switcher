# Security

Please report security problems privately with
[Report a vulnerability](https://github.com/tdk1007/g95nc-switcher/security/advisories/new), not in a public issue.

Worth knowing when you look for them:

- Scenes can run shell commands that the user typed in.
- `g95nc://` links are off by default. When they're on, a link can switch modes, and a link to a scene asks first.
- The app needs Accessibility permission to move windows.
- It listens on no network port. It sends events only to a web address the user enters.

Only the latest release gets fixes.
