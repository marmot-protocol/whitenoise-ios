# Debug Screens

A page in debug builds for the app's real screens over made-up data, so states that are hard to reach
can be opened directly. It stays empty until a part is added. Open it from **Settings → Developer
Tools → Debug Screens**, with the Developer Tools switch on.

## This branch is never merged

`ui-debug-views` is a long-lived branch. It has no pull request and must not be merged into `develop`
or any other branch. Fixes to the app go on their own branch, cut from `develop`, never from this one.

To bring it up to date, merge `develop` into it. Never rebase it, so it never needs a force-push:

```sh
git fetch origin
git merge origin/develop
```

## Only made-up data

The repository is public: no real names, keys, chats or screenshots of them. A state must never read
or change the profiles, chats, keys or notifications of the app it runs in.

## Parts

`Shared/` holds the page and the list of parts. Each part of the app gets its own folder beside it,
with that part's states and data.

- **Add a part:** make a folder with a `DebugPart` and add it to `DebugParts.all` in
  `Shared/DebugParts.swift`. Keep every file inside `#if DEBUG`.
- **Remove a part:** delete its folder and its entry in `DebugParts.all`. Parts don't use each other's
  code.

## Names

Every state has one name, such as "Sign In: wrong key", used only once across all parts, and no two
parts share a title. Use the name in screenshots and issues; the copy button beside it (**Copy Name**)
copies it.
