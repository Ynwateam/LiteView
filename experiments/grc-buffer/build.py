"""Build the larger GRC reader independently of the installed Switch module."""
from pathlib import Path
import shutil
import subprocess

root = Path(__file__).resolve().parents[2]
work = root / "experiments" / "grc-buffer" / "build"
nro = work / "module"
out = work / "LiteView-GRC-384K-Test"
(nro / "source").mkdir(parents=True, exist_ok=True)
original = root / "switch"

for name in ("Makefile", "liteview-nx.json"):
    shutil.copyfile(original / name, nro / name)

source = (original / "source" / "main.c").read_text()


def replace_once(before, after):
    global source
    if source.count(before) != 1:
        raise RuntimeError(f"Switch base code changed; expected exactly one: {before!r}")
    source = source.replace(before, after, 1)


replace_once("#define LV_MAX_PKT_DATA 0x40000", "#define LV_MAX_PKT_DATA 0x60000")
replace_once("alignas(0x1000) static u8 vbuf[0x32000];",
    "alignas(0x1000) static u8 vbuf[0x5f000];")
replace_once(
    """    u32 au_len = 0;
    bool has_slice = false, is_idr = false;""",
    """    u32 au_len = 0;
    bool has_slice = false, is_idr = false;
    u64 diagnostics_at = armGetSystemTick();
    u32 max_read = 0, read_failures = 0, full_reads = 0;
    Result last_error = 0;""")
replace_once(
    """        if (R_FAILED(rc) || data_size == 0) {
            svcSleepThread(2000000ULL);
            continue;
        }

        u64 au_pts""",
    """        if (R_FAILED(rc)) { read_failures++; last_error = rc; }
        if (R_SUCCEEDED(rc) && data_size > max_read) max_read = data_size;
        if (data_size >= sizeof(vbuf)) full_reads++;
        u64 now = armGetSystemTick();
        if (armTicksToNs(now - diagnostics_at) >= 5000000000ULL && max_read) {
            char trace[144];
            int len = snprintf(trace, sizeof(trace),
                "GRC 380 KiB max=%u full=%u errors=%u last=%08X",
                max_read, full_reads, read_failures, last_error);
            if (len > 0) ring_push(4, 0, (const u8 *)trace, (u32)len);
            diagnostics_at = now;
            max_read = read_failures = full_reads = last_error = 0;
        }
        if (R_FAILED(rc) || data_size == 0 || data_size > sizeof(vbuf)) {
            svcSleepThread(2000000ULL);
            continue;
        }

        u64 au_pts""")
replace_once(
    """    if (*au_len == 0) return;""",
    """    if (*au_len == 0) return;
    if (!*has_slice) {
        *au_len = 0;
        *is_idr = false;
        return;
    }""")
replace_once(
    """    bool has_slice = false, is_idr = false;
    u64 diagnostics_at""",
    """    bool has_slice = false, is_idr = false, truncated = false;
    u64 diagnostics_at""")
replace_once(
    """                    if (au_len > 0) {
                        flush_au(au_buf, &au_len, &has_slice, &is_idr, au_pts + (u64)frame_idx * 16667ULL);""",
    """                    if (au_len > 0) {
                        if (truncated) has_slice = false;
                        flush_au(au_buf, &au_len, &has_slice, &is_idr, au_pts + (u64)frame_idx * 16667ULL);
                        truncated = false;""")
replace_once(
    """                    if ((ntype == 1 || ntype == 5) && has_slice && nal_len > 1 && (nal[1] & 0x80)) {
                        flush_au(au_buf, &au_len, &has_slice, &is_idr, au_pts + (u64)frame_idx * 16667ULL);""",
    """                    if ((ntype == 1 || ntype == 5) && has_slice && nal_len > 1 && (nal[1] & 0x80)) {
                        if (truncated) has_slice = false;
                        flush_au(au_buf, &au_len, &has_slice, &is_idr, au_pts + (u64)frame_idx * 16667ULL);
                        truncated = false;""")
replace_once(
    """                        if (ntype == 1 || ntype == 5) has_slice = true;
                    }
                }""",
    """                        if (ntype == 1 || ntype == 5) has_slice = true;
                    } else {
                        truncated = true;
                        g_need_headers = true;
                    }
                }""")
replace_once(
    """        if (data_size < sizeof(vbuf)) {
            flush_au(au_buf, &au_len, &has_slice, &is_idr, au_pts + (u64)frame_idx * 16667ULL);
        }""",
    """        if (data_size < sizeof(vbuf)) {
            if (truncated) has_slice = false;
            flush_au(au_buf, &au_len, &has_slice, &is_idr, au_pts + (u64)frame_idx * 16667ULL);
            truncated = false;
        }""")

(nro / "source" / "main.c").write_text(source)
subprocess.run(["make", "-C", str(nro)], check=True)
title = out / "atmosphere" / "contents" / "4200000000004C56"
title.mkdir(parents=True, exist_ok=True)
shutil.copyfile(nro / "liteview-nx.nsp", title / "exefs.nsp")
toolbox = root / "dist" / "switch-sd" / title.relative_to(out) / "toolbox.json"
shutil.copyfile(toolbox, title / "toolbox.json")
shutil.copyfile(Path(__file__).with_name("README.md"), out / "README.md")
assert not (title / "flags" / "boot2.flag").exists()
print(out)
