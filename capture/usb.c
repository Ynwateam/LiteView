#include "usb.h"
#include "avc.h"
#include <stdalign.h>
#include <string.h>

#define LV_VID 0x057E
#define LV_PID 0x3006

enum { LV_USB_CHUNK = 65536 };
alignas(4096) static uint8_t g_dma[LV_USB_CHUNK];
static UsbDsInterface *g_iface;
static UsbDsEndpoint *g_ep_in;

Result lv_usb_open(void) {
    Result rc = usbDsInitialize();
    if (R_FAILED(rc)) return rc;

    if (hosversionAtLeast(5, 0, 0)) {
        rc = usbDsClearDeviceData();
        if (R_FAILED(rc)) goto fail;
        const u16 langs[] = {0x0409};
        u8 iManuf = 0, iProd = 0, iSerial = 0;
        rc = usbDsAddUsbLanguageStringDescriptor(NULL, langs, 1);
        if (R_SUCCEEDED(rc)) rc = usbDsAddUsbStringDescriptor(&iManuf, "Nintendo");
        if (R_SUCCEEDED(rc)) rc = usbDsAddUsbStringDescriptor(&iProd, "LiteView/1");
        if (R_SUCCEEDED(rc)) rc = usbDsAddUsbStringDescriptor(&iSerial, "0000000000000001");
        if (R_FAILED(rc)) goto fail;

        struct usb_device_descriptor dev_desc = {
            .bLength = USB_DT_DEVICE_SIZE,
            .bDescriptorType = USB_DT_DEVICE,
            .bcdUSB = 0x0110,
            .bDeviceClass = 0x00,
            .bDeviceSubClass = 0x00,
            .bDeviceProtocol = 0x00,
            .bMaxPacketSize0 = 0x40,
            .idVendor = LV_VID,
            .idProduct = LV_PID,
            .bcdDevice = 0x0100,
            .iManufacturer = iManuf,
            .iProduct = iProd,
            .iSerialNumber = iSerial,
            .bNumConfigurations = 0x01,
        };
        rc = usbDsSetUsbDeviceDescriptor(UsbDeviceSpeed_Full, &dev_desc);
        if (R_FAILED(rc)) goto fail;
        dev_desc.bcdUSB = 0x0200;
        rc = usbDsSetUsbDeviceDescriptor(UsbDeviceSpeed_High, &dev_desc);
        if (R_FAILED(rc)) goto fail;
        dev_desc.bcdUSB = 0x0300;
        dev_desc.bMaxPacketSize0 = 0x09;
        rc = usbDsSetUsbDeviceDescriptor(UsbDeviceSpeed_Super, &dev_desc);
        if (R_FAILED(rc)) goto fail;

        static const u8 bos[0x16] = {
            0x05, 0x0f, 0x16, 0x00, 0x02,
            0x07, 0x10, 0x02, 0x02, 0x00, 0x00, 0x00,
            0x0a, 0x10, 0x03, 0x00, 0x0e, 0x00, 0x01, 0x0a, 0x07, 0xff
        };
        rc = usbDsSetBinaryObjectStore(bos, sizeof(bos));
        if (R_FAILED(rc)) goto fail;

        rc = usbDsRegisterInterface(&g_iface);
        if (R_FAILED(rc)) goto fail;

        u8 ep_addr = (u8)(USB_ENDPOINT_IN | (g_iface->interface_index + 1));
        struct usb_interface_descriptor if_desc = {
            .bLength = USB_DT_INTERFACE_SIZE,
            .bDescriptorType = USB_DT_INTERFACE,
            .bInterfaceNumber = g_iface->interface_index,
            .bAlternateSetting = 0,
            .bNumEndpoints = 1,
            .bInterfaceClass = 0xff,
            .bInterfaceSubClass = 0x4c,
            .bInterfaceProtocol = 0x01,
            .iInterface = 0,
        };
        struct usb_endpoint_descriptor ep_desc = {
            .bLength = USB_DT_ENDPOINT_SIZE,
            .bDescriptorType = USB_DT_ENDPOINT,
            .bEndpointAddress = ep_addr,
            .bmAttributes = USB_TRANSFER_TYPE_BULK,
            .wMaxPacketSize = 0x40,
            .bInterval = 0,
        };
        struct usb_ss_endpoint_companion_descriptor ss_comp = {
            .bLength = USB_DT_SS_ENDPOINT_COMPANION_SIZE,
            .bDescriptorType = USB_DT_SS_ENDPOINT_COMPANION,
            .bMaxBurst = 0x0f,
            .bmAttributes = 0x00,
            .wBytesPerInterval = 0x0000,
        };

        rc = usbDsInterface_AppendConfigurationData(g_iface, UsbDeviceSpeed_Full, &if_desc, USB_DT_INTERFACE_SIZE);
        if (R_SUCCEEDED(rc)) rc = usbDsInterface_AppendConfigurationData(g_iface, UsbDeviceSpeed_Full, &ep_desc, USB_DT_ENDPOINT_SIZE);

        ep_desc.wMaxPacketSize = 0x200;
        if (R_SUCCEEDED(rc)) rc = usbDsInterface_AppendConfigurationData(g_iface, UsbDeviceSpeed_High, &if_desc, USB_DT_INTERFACE_SIZE);
        if (R_SUCCEEDED(rc)) rc = usbDsInterface_AppendConfigurationData(g_iface, UsbDeviceSpeed_High, &ep_desc, USB_DT_ENDPOINT_SIZE);

        ep_desc.wMaxPacketSize = 0x400;
        if (R_SUCCEEDED(rc)) rc = usbDsInterface_AppendConfigurationData(g_iface, UsbDeviceSpeed_Super, &if_desc, USB_DT_INTERFACE_SIZE);
        if (R_SUCCEEDED(rc)) rc = usbDsInterface_AppendConfigurationData(g_iface, UsbDeviceSpeed_Super, &ep_desc, USB_DT_ENDPOINT_SIZE);
        if (R_SUCCEEDED(rc)) rc = usbDsInterface_AppendConfigurationData(g_iface, UsbDeviceSpeed_Super, &ss_comp, USB_DT_SS_ENDPOINT_COMPANION_SIZE);
        if (R_FAILED(rc)) goto fail;

        rc = usbDsInterface_RegisterEndpoint(g_iface, &g_ep_in, ep_addr);
        if (R_FAILED(rc)) goto fail;
        rc = usbDsInterface_EnableInterface(g_iface);
        if (R_FAILED(rc)) goto fail;
        rc = usbDsEnable();
        if (R_FAILED(rc)) goto fail;
    } else {
        struct usb_interface_descriptor if_desc = {
            .bLength = USB_DT_INTERFACE_SIZE,
            .bDescriptorType = USB_DT_INTERFACE,
            .bInterfaceNumber = USBDS_DEFAULT_InterfaceNumber,
            .bAlternateSetting = 0,
            .bNumEndpoints = 1,
            .bInterfaceClass = 0xff,
            .bInterfaceSubClass = 0x4c,
            .bInterfaceProtocol = 0x01,
            .iInterface = 0,
        };
        struct usb_endpoint_descriptor ep_desc = {
            .bLength = USB_DT_ENDPOINT_SIZE,
            .bDescriptorType = USB_DT_ENDPOINT,
            .bEndpointAddress = USB_ENDPOINT_IN,
            .bmAttributes = USB_TRANSFER_TYPE_BULK,
            .wMaxPacketSize = 0x200,
            .bInterval = 0,
        };
        rc = usbDsGetDsInterface(&g_iface, &if_desc, "LiteView/1");
        if (R_FAILED(rc)) goto fail;
        rc = usbDsInterface_GetDsEndpoint(g_iface, &g_ep_in, &ep_desc);
        if (R_FAILED(rc)) goto fail;
        rc = usbDsInterface_EnableInterface(g_iface);
        if (R_FAILED(rc)) goto fail;
    }
    return 0;

fail:
    usbDsExit();
    return rc;
}

void lv_usb_close(void) {
    usbDsExit(); g_iface = NULL; g_ep_in = NULL;
}

bool lv_usb_connected(void) {
    UsbState state;
    return R_SUCCEEDED(usbDsGetState(&state)) && state == UsbState_Configured;
}

static bool write_chunk(size_t size) {
    armDCacheClean(g_dma, size);
    Event *event = &g_ep_in->CompletionEvent;
    eventClear(event);
    uint32_t urb;
    if (R_FAILED(usbDsEndpoint_PostBufferAsync(g_ep_in, g_dma, size, &urb))) return false;
    if (R_FAILED(eventWait(event, 100000000ULL))) {
        usbDsEndpoint_Cancel(g_ep_in);
        return false;
    }
    UsbDsReportData report;
    uint32_t requested, transferred;
    return R_SUCCEEDED(usbDsEndpoint_GetReportData(g_ep_in, &report)) &&
           R_SUCCEEDED(usbDsParseReportData(&report, urb, &requested, &transferred)) &&
           transferred == size;
}

bool lv_usb_send(void *ctx, uint8_t kind, uint64_t pts, const uint8_t *data, size_t size) {
    (void)ctx;
    uint8_t header[LV_HEADER_SIZE];
    if (!g_ep_in || !size || size > LV_AVC_MAX_AU || !lv_usb_connected()) return false;
    lv_header(header, kind, (uint32_t)size, pts);
    size_t remaining = size + sizeof(header);
    size_t prefix = sizeof(header);
    while (remaining) {
        size_t chunk = remaining < sizeof(g_dma) ? remaining : sizeof(g_dma);
        // A short final transfer wakes a host that requested a full 64 KiB.
        if (chunk < sizeof(g_dma) && chunk % 64 == 0) chunk--;
        if (prefix) memcpy(g_dma, header, prefix);
        memcpy(g_dma + prefix, data, chunk - prefix);
        if (!write_chunk(chunk)) return false;
        data += chunk - prefix;
        remaining -= chunk;
        prefix = 0;
    }
    return true;
}
