#!/usr/bin/env python3
"""
Cross-platform 64-bit Mach-O LC_LOAD_DYLIB injector (zero external dependencies).
Safely appends an LC_LOAD_DYLIB load command (e.g. @rpath/CustomLauncher.dylib)
into an ARM64 iOS Mach-O executable such as Payload/GTAV.app/GTA5.
"""

import argparse
import os
import struct
import sys

MH_MAGIC_64 = 0xFEEDFACF
LC_LOAD_DYLIB = 0xC
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_SEGMENT_64 = 0x19
LC_CODE_SIGNATURE = 0x1D


def align8(n: int) -> int:
    return (n + 7) & ~7


def align16k(n: int) -> int:
    return (n + 0x3FFF) & ~0x3FFF


def inject_dylib(binary_path: str, dylib_install_name: str, weak: bool = False, dry_run: bool = False) -> None:
    with open(binary_path, "rb") as f:
        data = bytearray(f.read())

    if len(data) < 32:
        raise ValueError("File too small to be a Mach-O binary.")

    magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, reserved = struct.unpack_from("<8I", data, 0)
    if magic != MH_MAGIC_64:
        raise ValueError(f"Unsupported Mach-O magic {hex(magic)} (expected 64-bit little-endian 0xFEEDFACF).")

    off = 32
    first_sect_offset = len(data)
    existing_dylibs = []
    kept_cmds = bytearray()
    kept_count = 0
    stripped_codesig = False
    codesig_dataoff = None
    linkedit_cmd_pos_in_kept = None
    linkedit_fileoff = None

    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<2I", data, off)
        if cmd == LC_CODE_SIGNATURE:
            codesig_dataoff, _codesig_datasize = struct.unpack_from("<2I", data, off + 8)
            stripped_codesig = True
            off += cmdsize
            continue
        if cmd in (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB):
            name_off = struct.unpack_from("<I", data, off + 8)[0]
            end = data.find(b"\x00", off + name_off, off + cmdsize)
            name = data[off + name_off:end].decode("utf-8", "replace")
            existing_dylibs.append(name)
        elif cmd == LC_SEGMENT_64:
            segname = data[off + 8:off + 24].split(b"\x00")[0].decode("ascii", "replace")
            if segname == "__LINKEDIT":
                linkedit_cmd_pos_in_kept = len(kept_cmds)
                linkedit_fileoff = struct.unpack_from("<Q", data, off + 40)[0]
            nsects = struct.unpack_from("<I", data, off + 64)[0]
            soff = off + 72
            for _ in range(nsects):
                sect_size, sect_offset = struct.unpack_from("<QI", data, soff + 40)
                if sect_size > 0 and sect_offset > 0 and sect_offset < first_sect_offset:
                    first_sect_offset = sect_offset
                soff += 80
        kept_cmds.extend(data[off:off + cmdsize])
        kept_count += 1
        off += cmdsize

    if dylib_install_name in existing_dylibs and not stripped_codesig:
        print(f"[inject_dylib] Already present: {dylib_install_name} (no changes made)")
        return

    # If we stripped LC_CODE_SIGNATURE, truncate the stale signature bytes at EOF and shrink __LINKEDIT
    if stripped_codesig and codesig_dataoff is not None and codesig_dataoff < len(data):
        if linkedit_cmd_pos_in_kept is not None and linkedit_fileoff is not None and codesig_dataoff >= linkedit_fileoff:
            new_le_filesize = codesig_dataoff - linkedit_fileoff
            new_le_vmsize = max(0x4000, align16k(new_le_filesize))
            # segment_command_64: vmsize @ +32, filesize @ +48
            struct.pack_into("<Q", kept_cmds, linkedit_cmd_pos_in_kept + 32, new_le_vmsize)
            struct.pack_into("<Q", kept_cmds, linkedit_cmd_pos_in_kept + 48, new_le_filesize)
        if not dry_run:
            del data[codesig_dataoff:]

    new_cmds = bytearray(kept_cmds)
    new_count = kept_count
    if dylib_install_name not in existing_dylibs:
        name_bytes = dylib_install_name.encode("utf-8") + b"\x00"
        new_cmdsize = align8(24 + len(name_bytes))
        cmd_id = LC_LOAD_WEAK_DYLIB if weak else LC_LOAD_DYLIB
        cmd_payload = struct.pack(
            "<6I",
            cmd_id,
            new_cmdsize,
            24,          # lc_str offset
            2,           # timestamp
            0x00010000,  # current_version 1.0.0
            0x00010000,  # compatibility_version 1.0.0
        ) + name_bytes.ljust(new_cmdsize - 24, b"\x00")
        new_cmds.extend(cmd_payload)
        new_count += 1

    new_sizeofcmds = len(new_cmds)
    available_space = first_sect_offset - 32
    if new_sizeofcmds > available_space:
        raise RuntimeError(
            f"Insufficient Mach-O header padding: need {new_sizeofcmds} bytes, "
            f"only {available_space} bytes available before first section at {hex(first_sect_offset)}."
        )

    print(f"[inject_dylib] Target      : {binary_path}")
    print(f"[inject_dylib] Dylib       : {dylib_install_name} ({'weak' if weak else 'strong'})")
    print(f"[inject_dylib] Stripped CS : {stripped_codesig} (truncated to {hex(codesig_dataoff) if codesig_dataoff else 'unchanged'})")
    print(f"[inject_dylib] Commands    : {ncmds} -> {new_count} (sizeofcmds {sizeofcmds} -> {new_sizeofcmds}, max {available_space})")

    if dry_run:
        print("[inject_dylib] Dry run complete; file not modified.")
        return

    clear_end = max(32 + sizeofcmds, 32 + new_sizeofcmds)
    data[32:clear_end] = b"\x00" * (clear_end - 32)
    data[32:32 + new_sizeofcmds] = new_cmds
    struct.pack_into("<2I", data, 16, new_count, new_sizeofcmds)

    with open(binary_path, "wb") as f:
        f.write(data)
    print("[inject_dylib] Injection succeeded.")


def main() -> int:
    parser = argparse.ArgumentParser(description="Inject LC_LOAD_DYLIB into a 64-bit Mach-O binary.")
    parser.add_argument("binary", help="Path to the 64-bit Mach-O executable (e.g. Payload/GTAV.app/GTA5)")
    parser.add_argument("dylib", help="Dylib install name (e.g. @rpath/CustomLauncher.dylib)")
    parser.add_argument("--weak", action="store_true", help="Use LC_LOAD_WEAK_DYLIB instead of LC_LOAD_DYLIB")
    parser.add_argument("--dry-run", action="store_true", help="Validate header padding without modifying file")
    args = parser.parse_args()

    if not os.path.isfile(args.binary):
        print(f"[inject_dylib] Error: file not found: {args.binary}", file=sys.stderr)
        return 1

    inject_dylib(args.binary, args.dylib, weak=args.weak, dry_run=args.dry_run)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
