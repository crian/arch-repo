# arch-repo

Personal Arch Linux package repository (`[crian]`), built automatically by
GitHub Actions and served from GitHub Pages:
<https://crian.github.io/arch-repo/$arch>

## Install

Add the repository to `/etc/pacman.conf`:

```ini
[crian]
SigLevel = Optional TrustAll
Server = https://crian.github.io/arch-repo/$arch
```

Then update and install:

```bash
sudo pacman -Syu
sudo pacman -S <package>
```

## Notes

- Packages are unsigned.
- Only `x86_64` is built and published.
- The repository database is `crian.db.tar.zst`.
