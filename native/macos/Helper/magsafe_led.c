#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define KERNEL_INDEX_SMC 2
#define SMC_CMD_READ_BYTES 5
#define SMC_CMD_WRITE_BYTES 6
#define SMC_CMD_READ_KEYINFO 9

typedef struct {
  char major;
  char minor;
  char build;
  char reserved[1];
  uint16_t release;
} SMCKeyData_vers_t;

typedef struct {
  uint16_t version;
  uint16_t length;
  uint32_t cpuPLimit;
  uint32_t gpuPLimit;
  uint32_t memPLimit;
} SMCKeyData_pLimitData_t;

typedef struct {
  uint32_t dataSize;
  uint32_t dataType;
  char dataAttributes;
} SMCKeyData_keyInfo_t;

typedef struct {
  uint32_t key;
  SMCKeyData_vers_t vers;
  SMCKeyData_pLimitData_t pLimitData;
  SMCKeyData_keyInfo_t keyInfo;
  char result;
  char status;
  char data8;
  uint32_t data32;
  uint8_t bytes[32];
} SMCKeyData_t;

_Static_assert(sizeof(SMCKeyData_t) == 80, "SMCKeyData_t must be 80 bytes");

static uint32_t str_to_fourcc(const char *s) {
  return ((uint32_t)(unsigned char)s[0] << 24) |
         ((uint32_t)(unsigned char)s[1] << 16) |
         ((uint32_t)(unsigned char)s[2] << 8) |
         ((uint32_t)(unsigned char)s[3]);
}

static kern_return_t smc_open(io_connect_t *conn) {
  CFMutableDictionaryRef matching = IOServiceMatching("AppleSMC");
  if (!matching) return kIOReturnError;

  io_iterator_t iter = 0;
  kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter);
  if (kr != kIOReturnSuccess) return kr;

  io_object_t device = IOIteratorNext(iter);
  IOObjectRelease(iter);
  if (!device) return kIOReturnNotFound;

  kr = IOServiceOpen(device, mach_task_self(), 0, conn);
  IOObjectRelease(device);
  return kr;
}

static kern_return_t smc_call(io_connect_t conn, SMCKeyData_t *in, SMCKeyData_t *out) {
  size_t outSize = sizeof(SMCKeyData_t);
  return IOConnectCallStructMethod(conn, KERNEL_INDEX_SMC, in, sizeof(SMCKeyData_t), out, &outSize);
}

static int smc_read_key(io_connect_t conn, const char *keyStr, uint8_t *outBytes, uint32_t *outSize) {
  SMCKeyData_t in = {0}, out = {0};
  in.key = str_to_fourcc(keyStr);
  in.data8 = SMC_CMD_READ_KEYINFO;

  kern_return_t kr = smc_call(conn, &in, &out);
  if (kr != kIOReturnSuccess || out.result != 0) {
    fprintf(stderr, "READ_KEYINFO(%s) failed: kr=0x%x smc_result=%d\n", keyStr, kr, out.result);
    return -1;
  }

  uint32_t size = out.keyInfo.dataSize;
  if (size == 0 || size > 32) {
    fprintf(stderr, "Unexpected dataSize=%u for %s\n", size, keyStr);
    return -1;
  }

  memset(&in, 0, sizeof(in));
  memset(&out, 0, sizeof(out));
  in.key = str_to_fourcc(keyStr);
  in.keyInfo.dataSize = size;
  in.data8 = SMC_CMD_READ_BYTES;

  kr = smc_call(conn, &in, &out);
  if (kr != kIOReturnSuccess || out.result != 0) {
    fprintf(stderr, "READ_BYTES(%s) failed: kr=0x%x smc_result=%d\n", keyStr, kr, out.result);
    return -1;
  }

  memcpy(outBytes, out.bytes, size);
  *outSize = size;
  return 0;
}

static int smc_write_u8(io_connect_t conn, const char *keyStr, uint8_t val) {
  SMCKeyData_t in = {0}, out = {0};
  in.key = str_to_fourcc(keyStr);
  in.data8 = SMC_CMD_READ_KEYINFO;

  kern_return_t kr = smc_call(conn, &in, &out);
  if (kr != kIOReturnSuccess || out.result != 0) {
    fprintf(stderr, "READ_KEYINFO(%s) failed: kr=0x%x smc_result=%d\n", keyStr, kr, out.result);
    return -1;
  }

  uint32_t size = out.keyInfo.dataSize;
  if (size == 0 || size > 32) {
    fprintf(stderr, "Unexpected dataSize=%u for %s\n", size, keyStr);
    return -1;
  }
  memset(&in, 0, sizeof(in));
  memset(&out, 0, sizeof(out));
  in.key = str_to_fourcc(keyStr);
  in.keyInfo.dataSize = size;
  in.data8 = SMC_CMD_WRITE_BYTES;
  in.bytes[0] = val;

  kr = smc_call(conn, &in, &out);
  if (kr != kIOReturnSuccess || out.result != 0) {
    fprintf(stderr, "WRITE_BYTES(%s, 0x%02x) failed: kr=0x%x smc_result=%d (need sudo?)\n",
            keyStr, val, kr, out.result);
    return -1;
  }
  return 0;
}

static void print_usage(const char *prog) {
  printf("Usage:\n");
  printf("  %s read              # Read current ACLC value (no sudo required)\n", prog);
  printf("  sudo %s <mode>       # Set MagSafe 3 LED mode:\n", prog);
  printf("     system   (0x00)   Restore macOS default charging LED\n");
  printf("     off      (0x01)   LED Off\n");
  printf("     green    (0x03)   Solid Green (e.g. Done)\n");
  printf("     orange   (0x04)   Solid Orange (e.g. Working)\n");
  printf("     slow     (0x06)   Slow Blink Orange (e.g. Waiting for approval)\n");
  printf("     fast     (0x07)   Fast Blink Orange (e.g. Error)\n");
  printf("     hex <XX>          Write raw hex byte (e.g. hex 04)\n");
}

int main(int argc, char **argv) {
  if (argc < 2) {
    print_usage(argv[0]);
    return 1;
  }

  io_connect_t conn = 0;
  kern_return_t kr = smc_open(&conn);
  if (kr != kIOReturnSuccess) {
    fprintf(stderr, "Failed to open AppleSMC: 0x%x\n", kr);
    return 1;
  }

  int rc = 0;
  if (strcmp(argv[1], "read") == 0) {
    uint8_t buf[32] = {0};
    uint32_t sz = 0;
    if (smc_read_key(conn, "ACLC", buf, &sz) == 0) {
      printf("ACLC (%u byte): 0x%02x\n", sz, buf[0]);
    } else {
      rc = 1;
    }
  } else {
    uint8_t code = 0x00;
    if (strcmp(argv[1], "system") == 0) code = 0x00;
    else if (strcmp(argv[1], "off") == 0) code = 0x01;
    else if (strcmp(argv[1], "green") == 0) code = 0x03;
    else if (strcmp(argv[1], "orange") == 0) code = 0x04;
    else if (strcmp(argv[1], "slow") == 0) code = 0x06;
    else if (strcmp(argv[1], "fast") == 0) code = 0x07;
    else if (strcmp(argv[1], "hex") == 0 && argc >= 3) {
      char *endptr = NULL;
      unsigned long parsed = strtoul(argv[2], &endptr, 16);
      if (endptr == argv[2] || *endptr != '\0' || parsed > 0xFFUL) {
        fprintf(stderr, "Invalid hex byte: %s\n", argv[2]);
        IOServiceClose(conn);
        return 1;
      }
      code = (uint8_t)parsed;
    } else {
      print_usage(argv[0]);
      IOServiceClose(conn);
      return 1;
    }

    if (smc_write_u8(conn, "ACLC", code) == 0) {
      printf("ACLC set to 0x%02x (%s)\n", code, argv[1]);
    } else {
      rc = 1;
    }
  }

  IOServiceClose(conn);
  return rc;
}
