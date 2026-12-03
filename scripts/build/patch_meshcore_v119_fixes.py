# SPDX-License-Identifier: GPL-3.0-or-later

# Issue #953: backport the MeshCore v1.19.0 core fixes that wadamesh needs onto
# the meshcomod core-v1.18.0 pin:
#
# - BaseChatMesh::onAckRecv() marked the ACK do-not-retransmit before testing
#   isRouteFlood(), which overwrites the header, so the return-path retry for
#   a contact still flooding at us never ran (meshcore-dev/MeshCore#3903).
# - Incoming DM / CLI text must be valid UTF-8 followed only by zero padding
#   (upstream "sec patch"), and the CLI reply buffer was 3 bytes too small for a
#   reflected-prefix reply (meshcore-dev/MeshCore#3807).
# - Empty contact slots (all-zero public key) are skipped when matching adverts,
#   peer hashes, name prefixes and public keys, and on remove. An empty slot is
#   otherwise a null-key peer matching src_hash 0x00 (meshcore-dev/MeshCore#3639).
# - sendGroupMessage() refuses a negative text_len, which memcpy() would read as
#   a huge size_t (meshcore-dev/MeshCore#3646).
# - Received packets whose LoRa header says "no CRC" are dropped: their payload
#   was never checked (meshcore-dev/MeshCore#3739).
#
# The C++ inserted below is taken from MeshCore v1.19.0 (MIT, (c) Scott Powell /
# rippleradios.com and contributors). This patch is temporary until a tagged
# meshcomod core-v1.19 dependency is pinned; then delete it.
#
# Idempotent and fail-closed, like patch_meshcore_rx_rearm.py: on a fresh
# checkout the pre-link action patches the newly fetched source and fails that
# first link; re-running compiles the patched source.

import os
import sys

MARKER = "wadamesh-meshcore-v119-fixes-patch"
TAG = "  // " + MARKER + " (#953)\n"
TOP_TAG = "// " + MARKER + " (#953)\n"

CONTACT_INFO_EDITS = (
    (
        "  bool isRemoteCLIAllowed() const { return flags & 0x10; }\n",
        "  bool isRemoteCLIAllowed() const { return flags & 0x10; }\n"
        + TAG
        + "  bool isEmptySlot() const {\n"
        "    for (int i = 0; i < PUB_KEY_SIZE; i++) {\n"
        "      if (id.pub_key[i] != 0) return false;\n"
        "    }\n"
        "    return true;\n"
        "  }\n",
    ),
)

UTF8_EDITS = (
    (
        "}  // namespace mesh\n",
        TOP_TAG
        + "inline bool isValidUtf8TextAndPadding(const uint8_t* data, size_t len) {\n"
        "  size_t offset = 0;\n"
        "  bool seen_null = false;\n"
        "  size_t null_pos = 0;\n"
        "  while (offset < len) {\n"
        "    const uint8_t first = static_cast<uint8_t>(data[offset]);\n"
        "    if (seen_null) {\n"
        "      if (first == 0) {   // OK, is zero padding\n"
        "        offset++;\n"
        "      } else if (offset == null_pos + 1 && first >= 4 && first != 0xFF) {   // OK, extended attempt byte (see composeMsgPacket)\n"
        "        offset++;\n"
        "      } else {\n"
        "        return false;   // Error, non-zero padding encountered\n"
        "      }\n"
        "    } else {\n"
        "      if (first == 0) {\n"
        "        seen_null = true;\n"
        "        null_pos = offset;\n"
        "        offset++;\n"
        "      } else {\n"
        "        size_t sequence_length = 0;\n"
        "\n"
        "        if (first < 0x20 && first != '\\t' && first != '\\n' && first != '\\r') {\n"
        "          return false; // control character\n"
        "        } else if (first <= 0x7F) {\n"
        "          sequence_length = 1;\n"
        "        } else if (first >= 0xC2 && first <= 0xDF) {\n"
        "          sequence_length = 2;\n"
        "        } else if (first >= 0xE0 && first <= 0xEF) {\n"
        "          sequence_length = 3;\n"
        "        } else if (first >= 0xF0 && first <= 0xF4) {\n"
        "          sequence_length = 4;\n"
        "        } else {\n"
        "          return false; // unsupported UTF-8 encoding\n"
        "        }\n"
        "        if (offset + sequence_length > len) return false;   // invalid UTF-8 encoding\n"
        "        for (size_t i = 1; i < sequence_length; i++) {\n"
        "          if (!isUtf8Continuation(data[offset + i])) return false;   // invalid UTF-8 encoding\n"
        "        }\n"
        "        offset += sequence_length;\n"
        "      }\n"
        "    }\n"
        "  }\n"
        "  return true;  // is OK\n"
        "}\n"
        "\n"
        "}  // namespace mesh\n",
    ),
)

BASE_CHAT_MESH_EDITS = (
    (
        "#include <Utils.h>\n",
        "#include <Utils.h>\n"
        "#include <helpers/UTF8Helpers.h>\n"
        + TOP_TAG,
    ),
    (
        "  for (int i = 0; i < num_contacts; i++) {\n"
        "    if (id.matches(contacts[i].id)) {  // is from one of our contacts\n",
        "  for (int i = 0; i < num_contacts; i++) {\n"
        "    if (contacts[i].isEmptySlot()) continue;\n"
        "    if (id.matches(contacts[i].id)) {  // is from one of our contacts\n",
    ),
    (
        "  for (int i = 0; i < num_contacts && n < MAX_SEARCH_RESULTS; i++) {\n"
        "    if (contacts[i].id.isHashMatch(hash)) {\n",
        "  for (int i = 0; i < num_contacts && n < MAX_SEARCH_RESULTS; i++) {\n"
        "    // An empty slot's all-zero key would match src_hash 0x00 as a null-key peer.\n"
        "    if (contacts[i].isEmptySlot()) continue;\n"
        "    if (contacts[i].id.isHashMatch(hash)) {\n",
    ),
    (
        "    data[len] = 0; // need to make a C string again, with null terminator\n"
        "\n"
        "    if (flags == TXT_TYPE_PLAIN) {\n",
        "    data[len] = 0; // need to make a C string again, with null terminator\n"
        "\n"
        "    size_t text_ofs = (flags == TXT_TYPE_SIGNED_PLAIN) ? 9 : 5;   // signed text starts after 4-byte sender prefix\n"
        "    if (len < text_ofs || !mesh::isValidUtf8TextAndPadding(&data[text_ofs], len - text_ofs)) {\n"
        "      MESH_DEBUG_PRINTLN(\"onPeerDataRecv: invalid text payload!\");\n"
        "    } else if (flags == TXT_TYPE_PLAIN) {\n",
    ),
    (
        "      uint8_t temp[166];\n",
        "      // 5-byte datagram header + 3-byte reflected CLI prefix + 160-byte reply text + NUL\n"
        "      uint8_t temp[169];\n",
    ),
    (
        "    packet->markDoNotRetransmit();   // ACK was for this node, so don't retransmit\n"
        "\n"
        "    if (packet->isRouteFlood() && from->out_path_len != OUT_PATH_UNKNOWN) {\n"
        "      // we have direct path, but other node is still sending flood, so maybe they didn't receive reciprocal path properly(?)\n"
        "      handleReturnPathRetry(*from, packet->path, packet->path_len);\n"
        "    }\n",
        "    if (packet->isRouteFlood() && from->out_path_len != OUT_PATH_UNKNOWN) {\n"
        "      // we have direct path, but other node is still sending flood, so maybe they didn't receive reciprocal path properly(?)\n"
        "      handleReturnPathRetry(*from, packet->path, packet->path_len);\n"
        "    }\n"
        "    // NOTE: must come after the isRouteFlood() test, as it overwrites the header\n"
        "    packet->markDoNotRetransmit();   // ACK was for this node, so don't retransmit\n",
    ),
    (
        "bool BaseChatMesh::sendGroupMessage(uint32_t timestamp, mesh::GroupChannel& channel, const char* sender_name, const char* text, int text_len) {\n",
        "bool BaseChatMesh::sendGroupMessage(uint32_t timestamp, mesh::GroupChannel& channel, const char* sender_name, const char* text, int text_len) {\n"
        "  if (text_len < 0) {   // memcpy() below would read this as a size_t, so clamping cannot catch it\n"
        "    MESH_DEBUG_PRINTLN(\"sendGroupMessage: invalid negative text_len=%d\", text_len);\n"
        "    return false;\n"
        "  }\n"
        "\n",
    ),
    (
        "    auto c = &contacts[i];\n"
        "    if (memcmp(c->name, name_prefix, len) == 0) return c;\n",
        "    auto c = &contacts[i];\n"
        "    if (c->isEmptySlot() || c->name[0] == 0) continue;\n"
        "    if (memcmp(c->name, name_prefix, len) == 0) return c;\n",
    ),
    (
        "    auto c = &contacts[i];\n"
        "    if (memcmp(c->id.pub_key, pub_key, prefix_len) == 0) return c;\n",
        "    auto c = &contacts[i];\n"
        "    if (c->isEmptySlot()) continue;\n"
        "    if (memcmp(c->id.pub_key, pub_key, prefix_len) == 0) return c;\n",
    ),
    (
        "  while (idx < num_contacts && !contacts[idx].id.matches(contact.id)) {\n",
        "  while (idx < num_contacts && (contacts[idx].isEmptySlot() || !contacts[idx].id.matches(contact.id))) {\n",
    ),
)

RADIOLIB_HEADER_EDITS = (
    (
        "  virtual bool isReceivingPacket() =0;\n",
        "  virtual bool isReceivingPacket() =0;\n"
        + TAG
        + "  virtual bool lastRxHadCRC() { return true; }\n",
    ),
)

RADIOLIB_SOURCE_EDITS = (
    (
        "      int err = _radio->readData(bytes, len);\n"
        "      if (err != RADIOLIB_ERR_NONE) {\n",
        "      int err = _radio->readData(bytes, len);\n"
        + "    " + TAG
        + "      if (err == RADIOLIB_ERR_NONE && !lastRxHadCRC()) {\n"
        "        err = RADIOLIB_ERR_LORA_HEADER_DAMAGED;  // header says no CRC, so the payload was never checked\n"
        "      }\n"
        "      if (err != RADIOLIB_ERR_NONE) {\n",
    ),
)


def wrapper_edits(radio, receiving_line):
    return (
        (
            receiving_line,
            TAG
            + "  bool lastRxHadCRC() override {\n"
            "    bool crc = true;\n"
            "    ((%s *)_radio)->getLoRaRxHeaderInfo(NULL, &crc);\n"
            "    return crc;\n"
            "  }\n" % radio
            + receiving_line,
        ),
    )


# (path relative to the MeshCore library root, edits)
TARGETS = (
    ("src/helpers/ContactInfo.h", CONTACT_INFO_EDITS),
    ("src/helpers/UTF8Helpers.h", UTF8_EDITS),
    ("src/helpers/BaseChatMesh.cpp", BASE_CHAT_MESH_EDITS),
    ("src/helpers/radiolib/RadioLibWrappers.h", RADIOLIB_HEADER_EDITS),
    ("src/helpers/radiolib/RadioLibWrappers.cpp", RADIOLIB_SOURCE_EDITS),
    ("src/helpers/radiolib/CustomSX1262Wrapper.h",
     wrapper_edits("CustomSX1262", "  bool isReceivingPacket() override { \n")),
    ("src/helpers/radiolib/CustomSX1268Wrapper.h",
     wrapper_edits("CustomSX1268", "  bool isReceivingPacket() override { \n")),
    ("src/helpers/radiolib/CustomLLCC68Wrapper.h",
     wrapper_edits("CustomLLCC68", "  bool isReceivingPacket() override { \n")),
    ("src/helpers/radiolib/CustomSTM32WLxWrapper.h",
     wrapper_edits("CustomSTM32WLx", "  bool isReceivingPacket() override { \n")),
    ("src/helpers/radiolib/CustomLR1110Wrapper.h",
     wrapper_edits("CustomLR1110", "  bool isReceivingPacket() override {\n")),
    ("src/helpers/radiolib/CustomLR1121Wrapper.h",
     wrapper_edits("CustomLR1121", "  bool isReceivingPacket() override {\n")),
    ("src/helpers/radiolib/CustomLR2021Wrapper.h",
     wrapper_edits("CustomLR2021", "  bool isReceivingPacket() override {\n")),
)


def apply_edits(source, edits, what):
    marker_count = source.count(MARKER)
    if marker_count == 0:
        for old, new in edits:
            if source.count(old) != 1 or source.count(new) != 0:
                raise RuntimeError(
                    "%s does not match core-v1.18.0 (MeshCore version drift?)" % what
                )
        patched = source
        for old, new in edits:
            patched = patched.replace(old, new, 1)
        for _, new in edits:
            if patched.count(new) != 1:
                raise RuntimeError("%s patch verification failed" % what)
        if patched.count(MARKER) != 1:
            raise RuntimeError("%s patch verification failed" % what)
        return patched, True
    if marker_count == 1 and all(source.count(new) == 1 for _, new in edits):
        return source, False
    raise RuntimeError("%s is partially patched (MeshCore version drift?)" % what)


def patch_root(meshcore_root):
    changed_any = False
    for rel, edits in TARGETS:
        path = os.path.join(meshcore_root, rel)
        with open(path, encoding="utf-8") as f:
            source = f.read()
        patched, changed = apply_edits(source, edits, rel)
        if changed:
            with open(path, "w", encoding="utf-8") as f:
                f.write(patched)
            changed_any = True
    return changed_any


def verify_root(meshcore_root):
    for rel, edits in TARGETS:
        with open(os.path.join(meshcore_root, rel), encoding="utf-8") as f:
            _, changed = apply_edits(f.read(), edits, rel)
        if changed:
            raise RuntimeError("%s is unpatched" % rel)


def self_test():
    for rel, edits in TARGETS:
        fixture = "before\n" + "middle\n".join(old for old, _ in edits) + "after\n"
        patched, changed = apply_edits(fixture, edits, rel)
        assert changed, rel
        assert patched.count(MARKER) == 1, rel
        same, changed = apply_edits(patched, edits, rel)
        assert not changed and same == patched, rel

        for invalid in ("unrelated\n", fixture + edits[0][0], "// " + MARKER + "\n" + fixture):
            try:
                apply_edits(invalid, edits, rel)
            except RuntimeError:
                pass
            else:
                raise AssertionError("%s: drifted or poisoned source must fail closed" % rel)

    ack = "".join(old for old, _ in BASE_CHAT_MESH_EDITS)
    patched, _ = apply_edits(ack, BASE_CHAT_MESH_EDITS, "BaseChatMesh.cpp")
    assert patched.index("handleReturnPathRetry") < patched.index("packet->markDoNotRetransmit()")
    assert "uint8_t temp[169];" in patched and "uint8_t temp[166];" not in patched
    print("patch_meshcore_v119_fixes self-test passed")


def install(platformio_env):
    meshcore_root = os.path.join(
        platformio_env.subst("$PROJECT_LIBDEPS_DIR"),
        platformio_env.subst("$PIOENV"),
        "MeshCore",
    )
    probe = os.path.join(meshcore_root, "src", "helpers", "BaseChatMesh.cpp")

    def apply_or_error():
        if not os.path.isfile(probe):
            return "MeshCore patch target is missing: %s" % meshcore_root
        try:
            changed = patch_root(meshcore_root)
        except (OSError, RuntimeError) as error:
            return str(error)
        print(
            "[patch_meshcore_v119_fixes] %s"
            % ("patched MeshCore core" if changed else "already patched")
        )
        return None

    if os.path.isfile(probe):
        error = apply_or_error()
        if error is not None:
            print("[patch_meshcore_v119_fixes] ERROR: %s" % error)
            platformio_env.Exit(1)
    else:
        print("[patch_meshcore_v119_fixes] MeshCore not fetched yet - patch deferred to pre-link check")

    def verify_patched(target, source, env):
        del target, source, env
        try:
            verify_root(meshcore_root)
            return 0
        except (OSError, RuntimeError):
            pass
        error = apply_or_error()
        if error is not None:
            print("[patch_meshcore_v119_fixes] ERROR: %s" % error)
            return 1
        print("[patch_meshcore_v119_fixes] ERROR: MeshCore was patched after compilation")
        print("[patch_meshcore_v119_fixes] ERROR: re-run `pio run` to compile the fix")
        return 1

    platformio_env.AddPreAction("$BUILD_DIR/${PROGNAME}.elf", verify_patched)


try:
    Import("env")  # noqa: F821 - provided by PlatformIO/SCons
except NameError:
    env = None

if env is not None:
    install(env)

if env is None and __name__ == "__main__":
    if len(sys.argv) == 2 and sys.argv[1] == "--self-test":
        self_test()
    elif len(sys.argv) == 3 and sys.argv[1] in ("--patch-root", "--verify-root"):
        try:
            if sys.argv[1] == "--patch-root":
                print("patch_meshcore_v119_fixes: %s"
                      % ("patched" if patch_root(sys.argv[2]) else "already patched"))
            else:
                verify_root(sys.argv[2])
                print("patch_meshcore_v119_fixes: verified")
        except (OSError, RuntimeError) as error:
            print("patch_meshcore_v119_fixes: ERROR: %s" % error, file=sys.stderr)
            raise SystemExit(1)
    else:
        raise SystemExit(
            "usage: patch_meshcore_v119_fixes.py (--self-test | --patch-root DIR | --verify-root DIR)"
        )
