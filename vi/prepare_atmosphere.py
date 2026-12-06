#!/usr/bin/env python3
"""Prepare an isolated Atmosphère 1.11.2 source tree for the VI observer."""
from pathlib import Path
import shutil
import sys

root = Path(sys.argv[1]).resolve(strict=True)
project = Path(__file__).resolve().parent
if not (root / "libraries/libstratosphere").is_dir():
    raise SystemExit("Expected an Atmosphère source tree")
module = root / "stratosphere/liteview-vi"
module.mkdir(exist_ok=True)

for name in ("Makefile", "system_module.mk"):
    shutil.copyfile(root / "stratosphere/dmnt" / name, module / name)
shutil.copytree(project / "source", module / "source", dirs_exist_ok=True)
shutil.copyfile(project.parent / "capture/bridge.h", module / "source/bridge.h")
shutil.copyfile(project / "liteview-vi.json", module / "liteview-vi.json")
for name in ("InputReport.h", "RumbleBridge.h"):
    shutil.copyfile(project.parent / "shared" / name, module / "source" / name)

serialization = root / "libraries/libstratosphere/include/stratosphere/sf/impl/sf_impl_command_serialization.hpp"
text = serialization.read_text()
if "g_liteview_child_handle" not in text:
    anchor = "#include <stratosphere/sf/hipc/sf_hipc_server_session_manager.hpp>"
    method = (
        "            NX_CONSTEXPR void SetOutObjectImpl(const HipcRequest &response, "
        "hipc::ServerSessionManager *manager, cmif::ServiceObjectHolder &&object) {"
    )
    assert text.count(anchor) == 1 and text.count(method) == 1
    text = text.replace(anchor, anchor + """

namespace ams::sf::impl {
    inline thread_local os::NativeHandle g_liteview_child_handle = os::InvalidNativeHandle;
}
""")
    text = text.replace(method, method + """
                if constexpr (Index == 0) {
                    if (g_liteview_child_handle != os::InvalidNativeHandle) {
                        response.move_handles[Index] = std::exchange(g_liteview_child_handle, os::InvalidNativeHandle);
                        return;
                    }
                }
""")
    serialization.write_text(text)

sessions = root / "libraries/libstratosphere/source/sf/hipc/sf_hipc_server_session_manager.cpp"
text = sessions.read_text()
if "liteview_copy_request" not in text:
    old = "        R_TRY(svc::SendSyncRequest(util::GetReference(m_forward_service)->session));"
    assert text.count(old) == 1
    text = text.replace(old, """        const auto liteview_copy_request = hipcParseRequest(m_saved_message.GetPointer());
        const Result forwarded = svc::SendSyncRequest(util::GetReference(m_forward_service)->session);
        for (u32 i = 0; i < liteview_copy_request.meta.num_copy_handles; ++i) {
            os::CloseNativeHandle(liteview_copy_request.data.copy_handles[i]);
        }
        R_TRY(forwarded);""")
    sessions.write_text(text)

if "lv_on_forward" not in text:
    fwd_sig = "    Result ServerSession::ForwardRequest(const cmif::ServiceDispatchContext &ctx) const {"
    fwd_parse = "            const auto response = hipcParseResponse(message_buffer);"
    assert text.count(fwd_sig) == 1 and text.count(fwd_parse) == 1
    text = text.replace(fwd_sig, "    extern \"C\" __attribute__((weak)) void lv_on_forward(u32, u32, u32, u32);\n" + fwd_sig)
    text = text.replace(fwd_parse, fwd_parse + """
            if (lv_on_forward && liteview_copy_request.meta.num_data_words >= 4) {
                const auto *hdr = reinterpret_cast<const CmifInHeader *>(
                    cmifGetAlignedDataStart(liteview_copy_request.data.data_words, m_saved_message.GetPointer()));
                if (hdr && hdr->magic == CMIF_IN_HEADER_MAGIC) {
                    lv_on_forward(hdr->command_id, response.num_move_handles,
                                  liteview_copy_request.meta.num_send_buffers + liteview_copy_request.meta.num_send_statics,
                                  liteview_copy_request.meta.num_recv_buffers + liteview_copy_request.meta.num_recv_statics);
                }
            }""")
    sessions.write_text(text)

if "lv_on_vi_layout" not in text:
    anchor = "    Result ServerSession::ForwardRequest(const cmif::ServiceDispatchContext &ctx) const {"
    reply = "            const auto response = hipcParseResponse(message_buffer);"
    assert text.count(anchor) == text.count(reply) == 1
    text = text.replace(anchor,
        '    extern "C" __attribute__((weak)) void lv_on_vi_layout(const void *, u64, const void *, size_t);\n' + anchor)
    text = text.replace(reply, reply + """
            // Observe 8225 without changing the applet's request or reply ABI.
            if (lv_on_vi_layout && liteview_copy_request.meta.num_recv_buffers == 1) {
                const bool domain = serviceIsDomain(util::GetReference(m_forward_service).get());
                const auto words = liteview_copy_request.data.data_words;
                const auto *request = static_cast<const u8 *>(
                    cmifGetAlignedDataStart(words, m_saved_message.GetPointer()));
                if (domain) request += sizeof(CmifDomainInHeader);
                const auto request_end = reinterpret_cast<const u8 *>(words + liteview_copy_request.meta.num_data_words);
                if (request <= request_end && static_cast<size_t>(request_end - request) >= sizeof(CmifInHeader)) {
                    const auto *header = reinterpret_cast<const CmifInHeader *>(request);
                    if (header->magic == CMIF_IN_HEADER_MAGIC && header->command_id == 8225u) {
                        const auto *out = static_cast<const u8 *>(cmifGetAlignedDataStart(response.data_words, message_buffer));
                        if (domain) out += sizeof(CmifDomainOutHeader);
                        const auto end = reinterpret_cast<const u8 *>(response.data_words + response.num_data_words);
                        constexpr size_t StoreBytesOffset = 8;
                        if (out <= end && static_cast<size_t>(end - out) >= sizeof(CmifOutHeader) + StoreBytesOffset + sizeof(u64)) {
                            const auto *out_header = reinterpret_cast<const CmifOutHeader *>(out);
                            if (out_header->magic == CMIF_OUT_HEADER_MAGIC && R_SUCCEEDED(out_header->result)) {
                                u64 bytes = 0;
                                std::memcpy(&bytes, out + sizeof(CmifOutHeader) + StoreBytesOffset, sizeof(bytes));
                                const auto *buf = liteview_copy_request.data.recv_buffers;
                                lv_on_vi_layout(ctx.srv_obj, bytes, hipcGetBufferAddress(buf), hipcGetBufferSize(buf));
                            }
                        }
                    }
                }
            }""")
    sessions.write_text(text)

if "lv_on_session_event" not in text:
    entry = "    Result ServerSessionManager::ProcessRequest(ServerSession *session, const cmif::PointerAndSize &message) {"
    dispatch = "                R_RETURN(this->DispatchManagerRequest(session, in_message, out_message));"
    failure = "                        /* All other results indicate something went very wrong. */"
    assert text.count(entry) == text.count(dispatch) == text.count(failure) == 1
    text = text.replace(entry,
        '    extern "C" __attribute__((weak)) void lv_on_session_event(u32, const void *, u32, u32, u32, u32);\n' + entry)
    text = text.replace(dispatch, """                {
                    if (lv_on_session_event) {
                        const auto request = hipcParseRequest(in_message.GetPointer());
                        const auto *header = reinterpret_cast<const CmifInHeader *>(
                            cmifGetAlignedDataStart(request.data.data_words, in_message.GetPointer()));
                        const uintptr_t end = in_message.GetAddress() + in_message.GetSize();
                        const uintptr_t address = reinterpret_cast<uintptr_t>(header);
                        if (address <= end && end - address >= sizeof(*header) && header->magic == CMIF_IN_HEADER_MAGIC) {
                            lv_on_session_event(1, session->m_srv_obj_holder.GetServiceObjectUnsafe(),
                                                header->command_id, cmif_command_type, 0, 0);
                        }
                    }
                    R_RETURN(this->DispatchManagerRequest(session, in_message, out_message));
                }""")
    request_type = "        switch (GetCmifCommandType(message)) {"
    assert text.count(request_type) == 1
    text = text.replace(request_type, """        const auto request_type = GetCmifCommandType(message);
        switch (request_type) {""")
    text = text.replace(failure, """                        if (lv_on_session_event) {
                            lv_on_session_event(2, session->m_srv_obj_holder.GetServiceObjectUnsafe(),
                                                request_type, 0, 0, 0);
                        }
""" + failure)
    sessions.write_text(text)

if "lv_on_hid_forward" not in text:
    anchor = "    Result ServerSession::ForwardRequest(const cmif::ServiceDispatchContext &ctx) const {"
    reply = "            const auto response = hipcParseResponse(message_buffer);"
    assert text.count(anchor) == text.count(reply) == 1
    text = text.replace(anchor, """    extern "C" __attribute__((weak)) void lv_on_hid_forward(
        const HipcParsedRequest &, const void *, size_t, const void *, size_t,
        const HipcResponse &, void *, bool, u32);
""" + anchor)
    text = text.replace(reply, reply + """
            if (lv_on_hid_forward) {
                const auto &service = util::GetReference(m_forward_service);
                lv_on_hid_forward(liteview_copy_request, m_saved_message.GetPointer(), m_saved_message.GetSize(),
                                  m_pointer_buffer.GetPointer(), m_pointer_buffer.GetSize(), response,
                                  message_buffer, serviceIsDomain(service.get()), service->object_id);
            }""")
    sessions.write_text(text)

# The observer consumes neither the software JPEG decoder nor its SDK headers.
# Also disable GCC precompiled headers (~491 MB) so libstratosphere builds on low-disk hosts.
library_make = root / "libraries/libstratosphere/libstratosphere.mk"
text = library_make.read_text()
line = "CPPFILES    :=\t$(call FIND_SOURCE_FILES,$(SOURCES),cpp)"
assert text.count(line) == 1
skip = "CPPFILES    := $(filter-out decodersrv_software_jpeg_%,$(CPPFILES))"
if skip not in text:
    text = text.replace(line, f"{line}\n{skip}")
pch_line = "PRECOMPILED_HEADERS := include/stratosphere.hpp"
if pch_line in text:
    text = text.replace(pch_line, "PRECOMPILED_HEADERS :=")
library_make.write_text(text)
