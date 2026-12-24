#!/usr/bin/env python3
"""Build the downloadable local service bundle without credentials or venvs."""
import hashlib
import json
import sys
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / 'site' / 'downloads'


ARCHIVE = OUT / 'hello-microduck-local.zip'
TEXT_EXTENSIONS = {'.py', '.js', '.mjs', '.cjs', '.css', '.html', '.md', '.json', '.txt', '.command', '.cmd', '.yml', '.yaml', '.toml', '.svg'}
TEXT_NAMES = {'.gitignore', '_redirects', 'LICENSE'}


def canonical_bytes(path: Path) -> bytes:
    """统一文本文件为 LF，避免 Windows(CRLF) 与 Linux CI(LF) 打包结果不一致。"""
    data = path.read_bytes()
    if path.suffix.lower() in TEXT_EXTENSIONS or path.name in TEXT_NAMES:
        return data.replace(b'\r\n', b'\n')
    return data


def bundle_files():
    files = []
    for directory in ['backend', 'tools/feetech', 'scripts', 'src', 'tool', 'docs']:
        for path in (ROOT / directory).rglob('*'):
            relative = path.relative_to(ROOT)
            if path.is_file() and not any(part.startswith('.') or part == '__pycache__' for part in relative.parts):
                files.append(path)
    for name in ['start.command', 'start.cmd', 'build.py', 'README.md', '.gitignore']:
        files.append(ROOT / name)
    # Include prebuilt tutorial assets for the local preview, never its downloads.
    files += [p for p in (ROOT / 'site').rglob('*') if p.is_file() and OUT not in p.parents and not any(x.startswith('.') for x in p.relative_to(ROOT).parts)]
    return sorted(set(files))


def check():
    """下载包里的文件必须和源码逐字节一致，供 CI 使用。"""
    expected = {'hello-microduck/' + p.relative_to(ROOT).as_posix(): p for p in bundle_files()}
    with ZipFile(ARCHIVE) as bundle:
        names = set(bundle.namelist())
        stale = [n for n in sorted(names & set(expected)) if bundle.read(n) != canonical_bytes(expected[n])]
    problems = stale + sorted(names ^ set(expected))
    digest = hashlib.sha256(ARCHIVE.read_bytes()).hexdigest()
    if digest not in (OUT / 'SHA256SUMS.txt').read_text(encoding='utf-8'):
        problems.append('SHA256SUMS.txt')
    if problems:
        sys.exit('下载包不是最新的，请运行 python3 build.py 后重新提交：\n' + '\n'.join(problems[:20]))
    print('下载包与源码一致')


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    archive = ARCHIVE
    with ZipFile(archive, 'w', compression=ZIP_DEFLATED, compresslevel=9) as bundle:
        for path in bundle_files():
            info = ZipInfo('hello-microduck/' + path.relative_to(ROOT).as_posix(), (2026, 11, 6, 0, 0, 0))
            info.compress_type = ZIP_DEFLATED
            mode = 0o100755 if path.name == 'start.command' else 0o100644
            info.external_attr = mode << 16
            bundle.writestr(info, canonical_bytes(path), compress_type=ZIP_DEFLATED, compresslevel=9)
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    (OUT / 'SHA256SUMS.txt').write_text('%s  %s\n' % (digest, archive.name), encoding='utf-8', newline='\n')
    license_path = ROOT / 'tools/feetech/LICENSE'
    software_path = ROOT / 'tools/feetech/FD1.9.8.5(250729).7z'
    for path in [license_path, software_path]:
        (OUT / path.name).write_bytes(path.read_bytes())
    manifest = {'file': archive.name, 'sha256': digest, 'bytes': archive.stat().st_size,
                'fd_sha256': hashlib.sha256(software_path.read_bytes()).hexdigest()}
    (OUT / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n', encoding='utf-8', newline='\n')
    print('本机部署包：%s（%s bytes）' % (archive.relative_to(ROOT), archive.stat().st_size))
    print('SHA256: ' + digest)


if __name__ == '__main__':
    check() if '--check' in sys.argv else main()
