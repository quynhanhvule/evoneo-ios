#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <CoreBluetooth/CoreBluetooth.h>

static NSString *const kDeviceName  = @"EvoNeo-BMS";
static NSString *const kServiceUUID = @"6E400001-B5A3-F393-E0A9-E50E24DCCA9E";
static NSString *const kRxCharUUID  = @"6E400002-B5A3-F393-E0A9-E50E24DCCA9E";
static NSString *const kTxCharUUID  = @"6E400003-B5A3-F393-E0A9-E50E24DCCA9E";

@interface ViewController : UIViewController <WKScriptMessageHandler, WKNavigationDelegate, CBCentralManagerDelegate, CBPeripheralDelegate>
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, strong) CBCentralManager *centralManager;
@property (nonatomic, strong) CBPeripheral *peripheral;
@property (nonatomic, strong) CBCharacteristic *rxCharacteristic;
@property (nonatomic, strong) NSMutableString *rxBuffer;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *frameParts;
@property (nonatomic, assign) NSInteger currentFrameSeq;
@property (nonatomic, assign) NSInteger expectedFrameTotal;
@property (nonatomic, assign) NSTimeInterval lastFrameStartSec;
@property (nonatomic, strong) NSTimer *rssiTimer;
@property (nonatomic, assign) BOOL lightTheme;
@property (nonatomic, assign) BOOL webLoaded;
@property (nonatomic, copy) NSString *lastBleStatusText;
@property (nonatomic, assign) BOOL lastBleConnected;
@end

@implementation ViewController

- (UIStatusBarStyle)preferredStatusBarStyle {
    return self.lightTheme ? UIStatusBarStyleDefault : UIStatusBarStyleLightContent;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.lightTheme = NO;
    self.webLoaded = NO;
    self.lastBleStatusText = @"BLE: Đang khởi tạo...";
    self.lastBleConnected = NO;
    self.currentFrameSeq = -1;
    self.expectedFrameTotal = 0;
    self.lastFrameStartSec = 0;

    self.view.backgroundColor = [UIColor colorWithRed:5/255.0 green:6/255.0 blue:8/255.0 alpha:1.0];
    self.rxBuffer = [NSMutableString string];
    self.frameParts = [NSMutableDictionary dictionary];

    WKWebViewConfiguration *config = [[WKWebViewConfiguration alloc] init];
    [config.userContentController addScriptMessageHandler:self name:@"bleConnect"];
    [config.userContentController addScriptMessageHandler:self name:@"bleSend"];
    [config.userContentController addScriptMessageHandler:self name:@"setTheme"];

    self.webView = [[WKWebView alloc] initWithFrame:self.view.bounds configuration:config];
    self.webView.navigationDelegate = self;
    self.webView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.webView.opaque = NO;
    self.webView.backgroundColor = [UIColor clearColor];
    self.webView.scrollView.bounces = NO;
    self.webView.scrollView.backgroundColor = [UIColor clearColor];
    if (@available(iOS 11.0, *)) {
        self.webView.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    }
    [self.view addSubview:self.webView];

    NSURL *wwwURL = [[NSBundle mainBundle].resourceURL URLByAppendingPathComponent:@"www"];
    NSURL *indexURL = [wwwURL URLByAppendingPathComponent:@"index.html"];
    [self.webView loadFileURL:indexURL allowingReadAccessToURL:wwwURL];

    self.centralManager = [[CBCentralManager alloc] initWithDelegate:self queue:nil];
}

- (void)dealloc {
    [self.rssiTimer invalidate];
    self.rssiTimer = nil;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.webView.frame = self.view.bounds;
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    self.webLoaded = YES;
    [self setBleBadge:self.lastBleStatusText connected:self.lastBleConnected];
}

- (NSString *)escapeForJS:(NSString *)str {
    if (!str) return @"";
    NSString *s = [str stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    s = [s stringByReplacingOccurrencesOfString:@"'" withString:@"\\'"];
    s = [s stringByReplacingOccurrencesOfString:@"\r" withString:@""];
    s = [s stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    s = [s stringByReplacingOccurrencesOfString:@"\u2028" withString:@"\\u2028"];
    s = [s stringByReplacingOccurrencesOfString:@"\u2029" withString:@"\\u2029"];
    return s;
}

- (void)evalJS:(NSString *)js {
    if (!self.webLoaded) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.webView evaluateJavaScript:js completionHandler:nil];
    });
}

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    if ([message.name isEqualToString:@"bleConnect"]) {
        if (self.peripheral && self.peripheral.state == CBPeripheralStateConnected) {
            [self.peripheral readRSSI];
            [self setBleBadge:@"BLE: Đã nối" connected:YES];
        } else {
            [self startScan];
        }
    } else if ([message.name isEqualToString:@"bleSend"]) {
        if ([message.body isKindOfClass:[NSString class]]) {
            [self sendBleCommand:(NSString *)message.body];
        }
    } else if ([message.name isEqualToString:@"setTheme"]) {
        if ([message.body isKindOfClass:[NSString class]]) {
            NSString *t = (NSString *)message.body;
            self.lightTheme = [t isEqualToString:@"pink"];
            if (self.lightTheme) {
                self.view.backgroundColor = [UIColor colorWithRed:255/255.0 green:245/255.0 blue:249/255.0 alpha:1.0];
            } else {
                self.view.backgroundColor = [UIColor colorWithRed:5/255.0 green:6/255.0 blue:8/255.0 alpha:1.0];
            }
            [self setNeedsStatusBarAppearanceUpdate];
        }
    }
}

- (void)sendBleCommand:(NSString *)command {
    if (!command || command.length == 0) return;
    if (!self.peripheral || self.peripheral.state != CBPeripheralStateConnected || !self.rxCharacteristic) {
        NSString *js = [NSString stringWithFormat:@"window.onCommandStatus && window.onCommandStatus('%@', false, 'Chưa kết nối BLE');", [self escapeForJS:command]];
        [self evalJS:js];
        return;
    }

    NSData *data = [command dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return;

    CBCharacteristicWriteType writeType = CBCharacteristicWriteWithResponse;
    if (self.rxCharacteristic.properties & CBCharacteristicPropertyWriteWithoutResponse) {
        writeType = CBCharacteristicWriteWithoutResponse;
    }
    [self.peripheral writeValue:data forCharacteristic:self.rxCharacteristic type:writeType];

    NSString *js = [NSString stringWithFormat:@"window.onCommandStatus && window.onCommandStatus('%@', true, 'Đã gửi');", [self escapeForJS:command]];
    [self evalJS:js];
}

- (void)setBleBadge:(NSString *)text connected:(BOOL)connected {
    self.lastBleStatusText = text;
    self.lastBleConnected = connected;
    if (!self.webLoaded) return;
    NSString *safeText = [self escapeForJS:text];
    NSString *js = [NSString stringWithFormat:@"window.updateBleStatus && window.updateBleStatus('%@', %@);", safeText, connected ? @"true" : @"false"];
    [self evalJS:js];
}

- (void)sendRssiToJS:(NSNumber *)rssi {
    if (!rssi) return;
    NSString *js = [NSString stringWithFormat:@"window.updateBleRssi && window.updateBleRssi(%d);", [rssi intValue]];
    [self evalJS:js];
}

- (void)sendRawDebugToJS:(NSString *)raw {
    if (!raw || raw.length == 0) return;
    NSString *snippet = raw.length > 220 ? [raw substringToIndex:220] : raw;
    NSString *js = [NSString stringWithFormat:@"window.onBleRawChunk && window.onBleRawChunk('%@');", [self escapeForJS:snippet]];
    [self evalJS:js];
}

- (void)startRssiTimer {
    [self.rssiTimer invalidate];
    self.rssiTimer = [NSTimer scheduledTimerWithTimeInterval:3.0
                                                      target:self
                                                    selector:@selector(pollRssi)
                                                    userInfo:nil
                                                     repeats:YES];
}

- (void)stopRssiTimer {
    [self.rssiTimer invalidate];
    self.rssiTimer = nil;
}

- (void)pollRssi {
    if (self.peripheral && self.peripheral.state == CBPeripheralStateConnected) {
        [self.peripheral readRSSI];
    }
}

- (void)startScan {
    if (self.centralManager.state == CBManagerStatePoweredOn) {
        [self setBleBadge:@"BLE: Đang quét..." connected:NO];
        [self.centralManager scanForPeripheralsWithServices:@[[CBUUID UUIDWithString:kServiceUUID]] options:nil];
    } else {
        [self setBleBadge:@"BLE: Bật BT lên!" connected:NO];
    }
}

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    if (central.state == CBManagerStatePoweredOn) {
        [self startScan];
    } else {
        [self stopRssiTimer];
        self.rxCharacteristic = nil;
        [self setBleBadge:@"BLE: Đang tắt" connected:NO];
    }
}

- (void)centralManager:(CBCentralManager *)central didDiscoverPeripheral:(CBPeripheral *)peripheral advertisementData:(NSDictionary *)advertisementData RSSI:(NSNumber *)RSSI {
    NSString *name = peripheral.name ?: advertisementData[CBAdvertisementDataLocalNameKey];
    if ([name isEqualToString:kDeviceName] || peripheral.name == nil) {
        self.peripheral = peripheral;
        self.peripheral.delegate = self;
        [central stopScan];
        [self sendRssiToJS:RSSI];
        [self setBleBadge:@"BLE: Đang nối..." connected:NO];
        [central connectPeripheral:peripheral options:nil];
    }
}

- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)peripheral {
    [self setBleBadge:@"BLE: Đã nối" connected:YES];
    [self startRssiTimer];
    [peripheral readRSSI];
    [peripheral discoverServices:@[[CBUUID UUIDWithString:kServiceUUID]]];
}

- (void)centralManager:(CBCentralManager *)central didDisconnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
    [self stopRssiTimer];
    self.rxCharacteristic = nil;
    [self.rxBuffer setString:@""];
    [self.frameParts removeAllObjects];
    self.currentFrameSeq = -1;
    self.expectedFrameTotal = 0;
    [self setBleBadge:@"BLE: Mất kết nối" connected:NO];
    [self startScan];
}

- (void)peripheral:(CBPeripheral *)peripheral didReadRSSI:(NSNumber *)RSSI error:(NSError *)error {
    if (!error && RSSI) {
        [self sendRssiToJS:RSSI];
    }
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverServices:(NSError *)error {
    for (CBService *service in peripheral.services) {
        [peripheral discoverCharacteristics:@[[CBUUID UUIDWithString:kTxCharUUID], [CBUUID UUIDWithString:kRxCharUUID]] forService:service];
    }
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverCharacteristicsForService:(CBService *)service error:(NSError *)error {
    for (CBCharacteristic *c in service.characteristics) {
        if ([c.UUID isEqual:[CBUUID UUIDWithString:kTxCharUUID]]) {
            [peripheral setNotifyValue:YES forCharacteristic:c];
        } else if ([c.UUID isEqual:[CBUUID UUIDWithString:kRxCharUUID]]) {
            self.rxCharacteristic = c;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (self.peripheral && self.peripheral.state == CBPeripheralStateConnected && self.rxCharacteristic) {
                    long nowSec = (long)[[NSDate date] timeIntervalSince1970];
                    [self sendBleCommand:[NSString stringWithFormat:@"TIME:%ld", nowSec]];
                }
            });
        }
    }
}

- (void)forwardJsonLine:(NSString *)jsonLine {
    NSString *trimmed = [jsonLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([trimmed hasPrefix:@"{"] && [trimmed hasSuffix:@"}"]) {
        NSString *escaped = [self escapeForJS:trimmed];
        NSString *js = [NSString stringWithFormat:@"window.updateTelemetry && window.updateTelemetry('%@');", escaped];
        [self evalJS:js];
    }
}

// Khớp 100% logic assembleChunk() của BleTelemetryManager.kt (có timeout 1.5s)
- (void)assembleChunkWithSeq:(NSInteger)seq index:(NSInteger)idx total:(NSInteger)total payload:(NSString *)payload {
    if (total <= 0 || total > 32 || idx < 0 || idx >= total) return;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (seq != self.currentFrameSeq || (now - self.lastFrameStartSec) > 1.5) {
        self.currentFrameSeq = seq;
        self.expectedFrameTotal = total;
        self.lastFrameStartSec = now;
        [self.frameParts removeAllObjects];
    }
    self.frameParts[@(idx)] = payload ?: @"";
    if ((NSInteger)self.frameParts.count == self.expectedFrameTotal) {
        NSMutableString *assembled = [NSMutableString string];
        BOOL complete = YES;
        for (NSInteger i = 0; i < self.expectedFrameTotal; i++) {
            NSString *part = self.frameParts[@(i)];
            if (!part) {
                complete = NO;
                break;
            }
            [assembled appendString:part];
        }
        [self.frameParts removeAllObjects];
        self.currentFrameSeq = -1;
        if (complete) {
            [self forwardJsonLine:assembled];
        }
    }
}

// Trả về YES nếu đã xử lý trọn gói (không cần đưa vào rxBuffer chờ '\n')
- (BOOL)processPacketImmediate:(NSString *)packet {
    NSString *clean = [packet stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (clean.length == 0) return YES;

    // 1. Định dạng F|seq|idx/total|payload (giống BleTelemetryManager.kt)
    if ([clean hasPrefix:@"F|"]) {
        NSRange s1 = [clean rangeOfString:@"|"];
        if (s1.location != NSNotFound && s1.location + 1 < clean.length) {
            NSRange s2 = [clean rangeOfString:@"|" options:0 range:NSMakeRange(s1.location + 1, clean.length - s1.location - 1)];
            if (s2.location != NSNotFound && s2.location + 1 < clean.length) {
                NSRange s3 = [clean rangeOfString:@"|" options:0 range:NSMakeRange(s2.location + 1, clean.length - s2.location - 1)];
                if (s3.location != NSNotFound) {
                    NSString *seqStr = [clean substringWithRange:NSMakeRange(s1.location + 1, s2.location - s1.location - 1)];
                    NSString *partStr = [clean substringWithRange:NSMakeRange(s2.location + 1, s3.location - s2.location - 1)];
                    NSRange slash = [partStr rangeOfString:@"/"];
                    if (slash.location != NSNotFound) {
                        NSInteger seq = [seqStr integerValue];
                        NSInteger idx = [[partStr substringToIndex:slash.location] integerValue];
                        NSInteger total = [[partStr substringFromIndex:slash.location + 1] integerValue];
                        NSString *payload = [clean substringFromIndex:s3.location + 1];
                        [self assembleChunkWithSeq:seq index:idx total:total payload:payload];
                        return YES;
                    }
                }
            }
        }
        return NO;
    }

    // 2. JSON trực tiếp trọn vẹn: {...} (KHÔNG cần '\n' ở cuối!)
    if ([clean hasPrefix:@"{"] && [clean hasSuffix:@"}"]) {
        [self forwardJsonLine:clean];
        return YES;
    }

    // 3. Định dạng seq,idx,total|payload (KHÔNG cần '\n' ở cuối!)
    NSRange pipeRange = [clean rangeOfString:@"|"];
    if (pipeRange.location != NSNotFound && pipeRange.location > 0) {
        NSString *header = [clean substringToIndex:pipeRange.location];
        NSArray<NSString *> *parts = [header componentsSeparatedByString:@","];
        if (parts.count == 3) {
            NSInteger seq = [parts[0] integerValue];
            NSInteger idx = [parts[1] integerValue];
            NSInteger total = [parts[2] integerValue];
            if (total > 0 && total <= 32) {
                NSString *payload = [clean substringFromIndex:pipeRange.location + 1];
                [self assembleChunkWithSeq:seq index:idx total:total payload:payload];
                return YES;
            }
        }
    }

    return NO;
}

- (void)peripheral:(CBPeripheral *)peripheral didUpdateValueForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
    if (!characteristic.value) return;
    NSString *chunk = [[NSString alloc] initWithData:characteristic.value encoding:NSUTF8StringEncoding];
    if (!chunk || chunk.length == 0) return;

    // Loại bỏ ký tự null '\0' nếu ESP32 gửi kèm
    chunk = [chunk stringByReplacingOccurrencesOfString:@"\0" withString:@""];
    [self sendRawDebugToJS:chunk];

    // Xử lý ngay từng gói notify KHÔNG chờ '\n' (giống Android BleTelemetryManager.kt)
    if ([chunk rangeOfString:@"\n"].location == NSNotFound) {
        if ([self processPacketImmediate:chunk]) {
            [self.rxBuffer setString:@""];
            return;
        }
    }

    // Fallback: gom các gói có '\n' hoặc JSON thô bị cắt mảnh
    [self.rxBuffer appendString:chunk];
    NSRange newlineRange;
    while ((newlineRange = [self.rxBuffer rangeOfString:@"\n"]).location != NSNotFound) {
        NSString *line = [self.rxBuffer substringToIndex:newlineRange.location];
        [self.rxBuffer deleteCharactersInRange:NSMakeRange(0, newlineRange.location + 1)];
        [self processPacketImmediate:line];
    }

    // Kiểm tra nếu rxBuffer đang chứa 1 JSON trọn vẹn {...} không có '\n'
    NSString *bufTrim = [self.rxBuffer stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([bufTrim hasPrefix:@"{"] && [bufTrim hasSuffix:@"}"]) {
        [self forwardJsonLine:bufTrim];
        [self.rxBuffer setString:@""];
    }

    if (self.rxBuffer.length > 8192) {
        [self.rxBuffer setString:@""];
    }
}

@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [[ViewController alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}
@end
