//
// bike_sensor.m - Native macOS CoreBluetooth bridge for Garmin Speed Sensor 2
// (and any standard BLE Cycling Speed & Cadence 0x1816 / 0x2A5B sensor).
//
// Streams live wheel RPM over local UDP ("RPM <value>\n") to Woof!
//
// Build:
//   clang -O2 -Wall -Wextra -fobjc-arc \
//     -framework Foundation -framework CoreBluetooth \
//     tools/bike_sensor.m -o tools/bike_sensor
//
// Usage:
//   ./tools/bike_sensor                  # auto-connect to first BLE CSC (0x1816) sensor
//   ./tools/bike_sensor --scan           # list nearby BLE devices (to check sensor type)
//   ./tools/bike_sensor --name Garmin    # filter peripheral name substring
//   ./tools/bike_sensor --port 47291     # UDP port (default: 47291)
//   ./tools/bike_sensor --wheel-mm 2105  # wheel circumference for mph/kmh display
//   ./tools/bike_sensor --simulate 85    # send a fixed RPM (for testing without bike)
//

#import <CoreBluetooth/CoreBluetooth.h>
#import <Foundation/Foundation.h>

#include <arpa/inet.h>
#include <math.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

static volatile sig_atomic_t g_running = 1;

static void handle_sig(int sig) {
    (void)sig;
    g_running = 0;
}

static double now_sec(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + (double)tv.tv_usec / 1e6;
}

static int open_udp_socket(const char *host, int port, struct sockaddr_in *addr) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) {
        perror("socket");
        return -1;
    }
    memset(addr, 0, sizeof(*addr));
    addr->sin_family = AF_INET;
    addr->sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, host, &addr->sin_addr) != 1) {
        fprintf(stderr, "Invalid host: %s\n", host);
        close(fd);
        return -1;
    }
    return fd;
}

static void send_rpm(int fd, const struct sockaddr_in *addr, double rpm) {
    char buf[64];
    int len = snprintf(buf, sizeof(buf), "RPM %.2f\n", rpm < 0.0 ? 0.0 : rpm);
    if (len > 0) {
        sendto(fd, buf, (size_t)len, 0, (const struct sockaddr *)addr, sizeof(*addr));
    }
}

static double g_tier_rpm[4] = {20.0, 60.0, 120.0, 180.0};

static const char *tier_label(double rpm) {
    if (rpm >= g_tier_rpm[3]) return "MAX ";
    if (rpm >= g_tier_rpm[2]) return "AGGR";
    if (rpm >= g_tier_rpm[1]) return "FAST";
    if (rpm >= g_tier_rpm[0]) return "EASY";
    return "IDLE";
}

static void load_calibration_file(const char *path, int *port, double *wheel_mm) {
    FILE *f = fopen(path, "r");
    if (!f) return;
    char line[256];
    while (fgets(line, sizeof(line), f)) {
        char key[64];
        double val = 0.0;
        if (sscanf(line, " %63[^= \t] = %lf", key, &val) != 2) {
            continue;
        }
        if (strcmp(key, "bike_rpm_tier1") == 0 && val >= 1.0) g_tier_rpm[0] = val;
        else if (strcmp(key, "bike_rpm_tier2") == 0 && val >= 1.0) g_tier_rpm[1] = val;
        else if (strcmp(key, "bike_rpm_tier3") == 0 && val >= 1.0) g_tier_rpm[2] = val;
        else if (strcmp(key, "bike_rpm_tier4") == 0 && val >= 1.0) g_tier_rpm[3] = val;
        else if (strcmp(key, "wheel_mm") == 0 && wheel_mm && val >= 500.0) *wheel_mm = val;
        else if (strcmp(key, "udp_port") == 0 && port && val >= 1024.0 && val <= 65535.0) *port = (int)val;
    }
    fclose(f);
}

@interface BikeSensorBridge : NSObject <CBCentralManagerDelegate, CBPeripheralDelegate>
@property (nonatomic, strong) CBCentralManager *central;
@property (nonatomic, strong) CBPeripheral *peripheral;
@property (nonatomic, strong) NSMutableSet<NSUUID *> *seenDevices;
@property (nonatomic, strong) NSTimer *tickTimer;
@property (nonatomic, assign) BOOL scanOnly;
@property (nonatomic, strong) NSString *nameFilter;
@property (nonatomic, assign) int udpFd;
@property (nonatomic, assign) struct sockaddr_in udpAddr;
@property (nonatomic, assign) double wheelMeters;
@property (nonatomic, assign) double startTime;
@property (nonatomic, assign) BOOL warnedNotFound;

// CSC wheel revolution tracking
@property (nonatomic, assign) BOOL hasPrevWheel;
@property (nonatomic, assign) uint32_t prevWheelRevs;
@property (nonatomic, assign) uint16_t prevWheelTime; // 1/1024 sec units
@property (nonatomic, assign) double lastRevWallTime;
@property (nonatomic, assign) double currentRpm;
@property (nonatomic, assign) BOOL subscribed;
@property (nonatomic, assign) BOOL connected;
@property (nonatomic, assign) double lastPrintTime;
@end

@implementation BikeSensorBridge

- (instancetype)initWithScanOnly:(BOOL)scanOnly
                      nameFilter:(NSString *)nameFilter
                           udpFd:(int)udpFd
                         udpAddr:(struct sockaddr_in)udpAddr
                     wheelMeters:(double)wheelMeters {
    self = [super init];
    if (self) {
        _scanOnly = scanOnly;
        _nameFilter = nameFilter;
        _udpFd = udpFd;
        _udpAddr = udpAddr;
        _wheelMeters = wheelMeters;
        _seenDevices = [NSMutableSet set];
        _startTime = now_sec();
        _central = [[CBCentralManager alloc] initWithDelegate:self queue:nil];
        _tickTimer = [NSTimer scheduledTimerWithTimeInterval:0.25
                                                      target:self
                                                    selector:@selector(onTick:)
                                                    userInfo:nil
                                                     repeats:YES];
    }
    return self;
}

- (void)startScanning {
    if (self.scanOnly) {
        printf("Scanning all nearby BLE devices (spin your bike wheel to wake the sensor)...\n");
        printf("Looking for Garmin Speed Sensor 2 / CSC Service (0x1816). Press Ctrl+C to stop.\n\n");
        [self.central scanForPeripheralsWithServices:nil
                                             options:@{CBCentralManagerScanOptionAllowDuplicatesKey: @NO}];
    } else {
        CBUUID *csc = [CBUUID UUIDWithString:@"1816"];
        printf("Scanning for BLE Cycling Speed & Cadence (0x1816) sensor...\n");
        printf("Spin your bike wheel to wake it. Press Ctrl+C to stop.\n");
        [self.central scanForPeripheralsWithServices:@[csc]
                                             options:@{CBCentralManagerScanOptionAllowDuplicatesKey: @NO}];
    }
}

- (void)onTick:(NSTimer *)timer {
    (void)timer;
    if (!g_running) {
        if (self.udpFd >= 0) {
            send_rpm(self.udpFd, &_udpAddr, 0.0);
        }
        if (self.peripheral) {
            [self.central cancelPeripheralConnection:self.peripheral];
        }
        CFRunLoopStop(CFRunLoopGetMain());
        return;
    }

    double now = now_sec();

    // Decay RPM to 0 if wheel hasn't reported a new revolution recently
    if (self.currentRpm > 0.0 && (now - self.lastRevWallTime) > 2.5) {
        self.currentRpm = 0.0;
    }

    if (!self.scanOnly) {
        if (self.udpFd >= 0) {
            send_rpm(self.udpFd, &_udpAddr, self.currentRpm);
        }

        if (!self.connected && !self.warnedNotFound && (now - self.startTime) > 12.0) {
            self.warnedNotFound = YES;
            printf("\nNo BLE CSC (0x1816) sensor found yet.\n");
            printf("- Spin the bike wheel to wake the Garmin Speed Sensor.\n");
            printf("- Disconnect it from your phone/Garmin Connect if already connected.\n");
            printf("- Run with --scan to inspect all nearby BLE devices.\n");
            printf("- If your sensor is the older original Garmin Speed Sensor (ANT+ only),\n");
            printf("  it will not appear over Bluetooth and needs a USB ANT+ dongle.\n\n");
            fflush(stdout);
        }

        if (self.connected && self.subscribed && (now - self.lastPrintTime) >= 0.25) {
            self.lastPrintTime = now;
            double mph = (self.currentRpm * self.wheelMeters * 60.0) / 1609.344;
            printf("\r[%s] RPM: %6.1f | Speed: %5.1f mph | Sensor: %s   ",
                   tier_label(self.currentRpm),
                   self.currentRpm,
                   mph,
                   self.peripheral.name ? self.peripheral.name.UTF8String : "CSC Sensor");
            fflush(stdout);
        }
    }
}

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    switch (central.state) {
        case CBManagerStatePoweredOn:
            [self startScanning];
            break;
        case CBManagerStateUnauthorized:
            fprintf(stderr, "Bluetooth permission denied. Allow Terminal in System Settings -> Privacy & Security -> Bluetooth.\n");
            g_running = 0;
            break;
        case CBManagerStatePoweredOff:
            fprintf(stderr, "Bluetooth is turned off. Enable Bluetooth on your iMac.\n");
            g_running = 0;
            break;
        case CBManagerStateUnsupported:
            fprintf(stderr, "Bluetooth Low Energy is not supported on this Mac.\n");
            g_running = 0;
            break;
        default:
            break;
    }
}

- (void)centralManager:(CBCentralManager *)central
 didDiscoverPeripheral:(CBPeripheral *)peripheral
     advertisementData:(NSDictionary<NSString *, id> *)advertisementData
                  RSSI:(NSNumber *)RSSI {
    NSString *name = peripheral.name ?: advertisementData[CBAdvertisementDataLocalNameKey] ?: @"(unnamed)";
    NSArray<CBUUID *> *uuids = advertisementData[CBAdvertisementDataServiceUUIDsKey];
    BOOL hasCSC = NO;
    for (CBUUID *u in uuids) {
        if ([u.UUIDString isEqualToString:@"1816"]) {
            hasCSC = YES;
            break;
        }
    }

    if (self.scanOnly) {
        if ([self.seenDevices containsObject:peripheral.identifier]) {
            return;
        }
        [self.seenDevices addObject:peripheral.identifier];
        NSString *uuidStr = uuids.count > 0
            ? [[uuids valueForKey:@"UUIDString"] componentsJoinedByString:@","]
            : @"-";
        // Highlight CSC or Garmin-like devices
        BOOL interesting = hasCSC || [name.lowercaseString containsString:@"garmin"]
                                  || [name.lowercaseString containsString:@"speed"]
                                  || [name.lowercaseString containsString:@"spd"]
                                  || [name.lowercaseString containsString:@"bike"]
                                  || [name.lowercaseString containsString:@"csc"];
        printf("%s %-30s RSSI=%4d  Services=[%s]  ID=%s\n",
               interesting ? ">>>" : "   ",
               name.UTF8String,
               RSSI.intValue,
               uuidStr.UTF8String,
               peripheral.identifier.UUIDString.UTF8String);
        fflush(stdout);
        return;
    }

    if (self.nameFilter && ![name.lowercaseString containsString:self.nameFilter.lowercaseString]) {
        return;
    }

    printf("Found sensor: %s (RSSI %d). Connecting...\n", name.UTF8String, RSSI.intValue);
    fflush(stdout);
    [central stopScan];
    self.peripheral = peripheral;
    self.peripheral.delegate = self;
    [central connectPeripheral:peripheral options:nil];
}

- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)peripheral {
    self.connected = YES;
    self.subscribed = NO;
    self.hasPrevWheel = NO;
    self.currentRpm = 0.0;
    printf("Connected to %s. Discovering CSC service...\n",
           peripheral.name ? peripheral.name.UTF8String : "sensor");
    fflush(stdout);
    [peripheral discoverServices:@[[CBUUID UUIDWithString:@"1816"]]];
}

- (void)centralManager:(CBCentralManager *)central
didFailToConnectPeripheral:(CBPeripheral *)peripheral
                 error:(NSError *)error {
    (void)peripheral;
    self.connected = NO;
    fprintf(stderr, "Failed to connect: %s. Retrying scan...\n",
            error ? error.localizedDescription.UTF8String : "unknown error");
    self.peripheral = nil;
    [self startScanning];
}

- (void)centralManager:(CBCentralManager *)central
didDisconnectPeripheral:(CBPeripheral *)peripheral
                 error:(NSError *)error {
    (void)peripheral;
    self.connected = NO;
    self.hasPrevWheel = NO;
    self.currentRpm = 0.0;
    send_rpm(self.udpFd, &_udpAddr, 0.0);
    if (g_running) {
        printf("\nSensor disconnected (%s). Rescanning...\n",
               error ? error.localizedDescription.UTF8String : "sleep/out of range");
        fflush(stdout);
        self.peripheral = nil;
        [self startScanning];
    }
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverServices:(NSError *)error {
    if (error) {
        fprintf(stderr, "Service discovery error: %s\n", error.localizedDescription.UTF8String);
        return;
    }
    for (CBService *svc in peripheral.services) {
        if ([svc.UUID.UUIDString isEqualToString:@"1816"]) {
            [peripheral discoverCharacteristics:@[[CBUUID UUIDWithString:@"2A5B"]]
                                     forService:svc];
        }
    }
}

- (void)peripheral:(CBPeripheral *)peripheral
didDiscoverCharacteristicsForService:(CBService *)service
             error:(NSError *)error {
    if (error) {
        fprintf(stderr, "Characteristic discovery error: %s\n", error.localizedDescription.UTF8String);
        return;
    }
    for (CBCharacteristic *ch in service.characteristics) {
        if ([ch.UUID.UUIDString isEqualToString:@"2A5B"]) {
            self.subscribed = YES;
            printf("Subscribed to CSC Measurement (0x2A5B). Start pedaling!\n");
            fflush(stdout);
            [peripheral setNotifyValue:YES forCharacteristic:ch];
        }
    }
}

- (void)peripheral:(CBPeripheral *)peripheral
didUpdateValueForCharacteristic:(CBCharacteristic *)characteristic
             error:(NSError *)error {
    (void)peripheral;
    if (error || !characteristic.value) {
        return;
    }

    const uint8_t *bytes = (const uint8_t *)characteristic.value.bytes;
    NSUInteger len = characteristic.value.length;
    if (len < 1) {
        return;
    }

    uint8_t flags = bytes[0];
    if (!(flags & 0x01) || len < 7) {
        return; // Wheel revolution data not present
    }

    uint32_t wheelRevs = (uint32_t)bytes[1]
                       | ((uint32_t)bytes[2] << 8)
                       | ((uint32_t)bytes[3] << 16)
                       | ((uint32_t)bytes[4] << 24);
    uint16_t wheelTime = (uint16_t)bytes[5]
                       | ((uint16_t)bytes[6] << 8);

    double now = now_sec();

    if (self.hasPrevWheel) {
        uint32_t dRevs = wheelRevs - self.prevWheelRevs;
        uint16_t dTime = (uint16_t)(wheelTime - self.prevWheelTime);

        if (dRevs > 0 && dTime > 0) {
            double dtSec = (double)dTime / 1024.0;
            double rpm = ((double)dRevs / dtSec) * 60.0;
            // Smooth lightly against single-sample jitter
            if (self.currentRpm > 0.0) {
                self.currentRpm = self.currentRpm * 0.35 + rpm * 0.65;
            } else {
                self.currentRpm = rpm;
            }
            self.lastRevWallTime = now;
        }
    }

    self.hasPrevWheel = YES;
    self.prevWheelRevs = wheelRevs;
    self.prevWheelTime = wheelTime;
}

@end

static void print_usage(const char *prog) {
    printf("Usage: %s [options]\n", prog);
    printf("  --scan              List nearby BLE devices (no UDP output)\n");
    printf("  --name <substr>     Only connect to peripheral whose name contains <substr>\n");
    printf("  --host <ip>         UDP destination host (default: 127.0.0.1)\n");
    printf("  --port <port>       UDP destination port (default: 47291)\n");
    printf("  --wheel-mm <mm>     Wheel circumference in mm for mph display (default: 2105)\n");
    printf("  --simulate <rpm>    Send a simulated RPM without Bluetooth (Ctrl+C to stop)\n");
    printf("  --help              Show this help\n");
}

int main(int argc, char **argv) {
    BOOL scanOnly = NO;
    const char *nameFilter = NULL;
    const char *host = "127.0.0.1";
    int port = 47291;
    double wheelMm = 2105.0;
    BOOL simulate = NO;
    double simRpm = 0.0;

    load_calibration_file("bike-calibration.cfg", &port, &wheelMm);

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--scan") == 0) {
            scanOnly = YES;
        } else if (strcmp(argv[i], "--name") == 0 && i + 1 < argc) {
            nameFilter = argv[++i];
        } else if (strcmp(argv[i], "--host") == 0 && i + 1 < argc) {
            host = argv[++i];
        } else if (strcmp(argv[i], "--port") == 0 && i + 1 < argc) {
            port = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--wheel-mm") == 0 && i + 1 < argc) {
            wheelMm = atof(argv[++i]);
        } else if (strcmp(argv[i], "--simulate") == 0 && i + 1 < argc) {
            simulate = YES;
            simRpm = atof(argv[++i]);
        } else if (strcmp(argv[i], "--help") == 0 || strcmp(argv[i], "-h") == 0) {
            print_usage(argv[0]);
            return 0;
        } else {
            fprintf(stderr, "Unknown option: %s\n", argv[i]);
            print_usage(argv[0]);
            return 1;
        }
    }

    if (port < 1024 || port > 65535) {
        fprintf(stderr, "Port must be between 1024 and 65535.\n");
        return 1;
    }

    signal(SIGINT, handle_sig);
    signal(SIGTERM, handle_sig);

    struct sockaddr_in udpAddr;
    int udpFd = -1;
    if (!scanOnly) {
        udpFd = open_udp_socket(host, port, &udpAddr);
        if (udpFd < 0) {
            return 1;
        }
        printf("Streaming bike RPM to udp://%s:%d\n", host, port);
    }

    if (simulate) {
        printf("Simulating %.1f RPM [%s] (press Ctrl+C to stop)...\n",
               simRpm, tier_label(simRpm));
        while (g_running) {
            send_rpm(udpFd, &udpAddr, simRpm);
            usleep(250000);
        }
        send_rpm(udpFd, &udpAddr, 0.0);
        close(udpFd);
        printf("Stopped.\n");
        return 0;
    }

    @autoreleasepool {
        NSString *filterStr = nameFilter ? [NSString stringWithUTF8String:nameFilter] : nil;
        BikeSensorBridge *bridge =
            [[BikeSensorBridge alloc] initWithScanOnly:scanOnly
                                            nameFilter:filterStr
                                                 udpFd:udpFd
                                               udpAddr:udpAddr
                                           wheelMeters:wheelMm / 1000.0];
        (void)bridge;
        CFRunLoopRun();
    }

    if (udpFd >= 0) {
        close(udpFd);
    }
    printf("\nStopped.\n");
    return 0;
}
