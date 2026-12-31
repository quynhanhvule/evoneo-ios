#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <CoreBluetooth/CoreBluetooth.h>

static NSString *const kDeviceName  = @"EvoNeo-BMS";
static NSString *const kServiceUUID = @"6E400001-B5A3-F393-E0A9-E50E24DCCA9E";
static NSString *const kRxCharUUID  = @"6E400002-B5A3-F393-E0A9-E50E24DCCA9E";
static NSString *const kTxCharUUID  = @"6E400003-B5A3-F393-E0A9-E50E24DCCA9E";

@interface ViewController : UIViewController <WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate, CBCentralManagerDelegate, CBPeripheralDelegate>
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, strong) CBCentralManager *centralManager;
@property (nonatomic, strong) CBPeripheral *peripheral;
@property (nonatomic, strong) CBCharacteristic *rxCharacteristic;
@property (nonatomic, strong) NSMutableData *rxDataBuffer;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSData *> *frameDataParts;
@property (nonatomic, assign) NSInteger currentFrameSeq;
@property (nonatomic, assign) NSInteger expectedFrameTotal;
@property (nonatomic, assign) NSTimeInterval lastFrameStartSec;
@property (nonatomic, assign) NSTimeInterval lastDebugPushSec;
@property (nonatomic, assign) NSTimeInterval lastPacketRecvSec;
@property (nonatomic, assign) BOOL inBackground;
@property (nonatomic, strong) NSTimer *rssiTimer;
@property (nonatomic, strong) NSTimer *flushTimer;
@property (nonatomic, assign) BOOL lightTheme;
@property (nonatomic, assign) BOOL webLoaded;
@property (nonatomic, copy) NSString *lastBleStatusText;
@property (nonatomic, assign) BOOL lastBleConnected;
@property (nonatomic, assign) NSUInteger rawNotifyCount;
@property (nonatomic, assign) NSUInteger assembledFrameCount;
@property (nonatomic, assign) NSUInteger partialFrameCount;
@property (nonatomic, assign) NSUInteger jsonInvalidCount;
@property (nonatomic, strong) NSRegularExpression *kvRegex;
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
    self.lastDebugPushSec = 0;
    self.lastPacketRecvSec = 0;
    self.inBackground = NO;
    self.rawNotifyCount = 0;
    self.assembledFrameCount = 0;
    self.partialFrameCount = 0;
    self.jsonInvalidCount = 0;

    // Regex tách từng cặp "key":value hợp lệ (kể cả mảng số cells:[...]), bỏ qua key bị cắt cụt
    self.kvRegex = [NSRegularExpression
        regularExpressionWithPattern:@"\"([A-Za-z_][A-Za-z0-9_]*)\"\\s*:\\s*(\"(?:[^\"\\\\]|\\\\.)*\"|-?\\d+(?:\\.\\d+)?(?:[eE][+-]?\\d+)?|true|false|null|\\[(?:\\s*-?\\d+(?:\\.\\d+)?\\s*,)*\\s*-?\\d+(?:\\.\\d+)?\\s*\\])(?=\\s*[,}\\]])"
        options:0
        error:nil];

    self.view.backgroundColor = [UIColor colorWithRed:5/255.0 green:6/255.0 blue:8/255.0 alpha:1.0];
    self.rxDataBuffer = [NSMutableData data];
    self.frameDataParts = [NSMutableDictionary dictionary];

    WKWebViewConfiguration *config = [[WKWebViewConfiguration alloc] init];
    [config.userContentController addScriptMessageHandler:self name:@"bleConnect"];
    [config.userContentController addScriptMessageHandler:self name:@"bleSend"];
    [config.userContentController addScriptMessageHandler:self name:@"setTheme"];

    self.webView = [[WKWebView alloc] initWithFrame:self.view.bounds configuration:config];
    self.webView.navigationDelegate = self;
    self.webView.UIDelegate = self;
    self.webView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.webView.opaque = NO;
    self.webView.backgroundColor = [UIColor clearColor];
    self.webView.scrollView.bounces = NO;
    self.webView.scrollView.backgroundColor = [UIColor clearColor];
    if (@available(iOS 11.0, *)) {
        self.webView.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    }
    [self.view addSubview:self.webView];

    [self loadLocalWebApp];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(handleAppWillResignActive) name:UIApplicationWillResignActiveNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(handleAppDidBecomeActive) name:UIApplicationDidBecomeActiveNotification object:nil];
    self.centralManager = [[CBCentralManager alloc] initWithDelegate:self queue:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self stopRssiTimer];
    [self cancelFlushTimer];
}

- (void)loadLocalWebApp {
    NSURL *resURL = [NSBundle mainBundle].resourceURL;
    NSURL *wwwURL = [resURL URLByAppendingPathComponent:@"www"];
    NSURL *indexURL = [wwwURL URLByAppendingPathComponent:@"index.html"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:indexURL.path]) {
        [self.webView loadFileURL:indexURL allowingReadAccessToURL:wwwURL];
    } else {
        NSURL *rootIndex = [resURL URLByAppendingPathComponent:@"index.html"];
        if ([fm fileExistsAtPath:rootIndex.path]) {
            [self.webView loadFileURL:rootIndex allowingReadAccessToURL:resURL];
        } else {
            NSArray *files = [fm contentsOfDirectoryAtPath:resURL.path error:nil];
            NSString *listStr = files ? [files componentsJoinedByString:@", "] : @"(không đọc được)";
            NSString *errHtml = [NSString stringWithFormat:@"<html><body style='background:#111;color:#fff;font-family:sans-serif;padding:40px;'><h2>Không tìm thấy www/index.html</h2><p>Đường dẫn kiểm tra:<br>%@</p><p>Các file trong app bundle:<br>%@</p></body></html>", indexURL.path, listStr];
            [self.webView loadHTMLString:errHtml baseURL:nil];
        }
    }
}

- (void)handleAppWillResignActive {
    self.inBackground = YES;
    [self stopRssiTimer];
    [self cancelFlushTimer];
}

- (void)handleAppDidBecomeActive {
    self.inBackground = NO;
    // Xóa bộ đệm dở dang sau khi app ở nền lâu để tránh kẹt parser
    [self.rxDataBuffer setLength:0];
    [self.frameDataParts removeAllObjects];
    self.currentFrameSeq = -1;
    self.expectedFrameTotal = 0;

    // Nếu WebView bị iOS 12 thu hồi RAM (màn trắng/đơ), tự nạp lại giao diện
    if (!self.webLoaded) {
        [self loadLocalWebApp];
    } else {
        [self evalJS:@"window.onAppResumed && window.onAppResumed();"];
    }

    if (!self.centralManager) return;
    if (self.centralManager.state != CBManagerStatePoweredOn) return;

    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (self.peripheral && self.peripheral.state == CBPeripheralStateConnected) {
        // Nếu quá 10 giây không nhận được gói BLE nào -> ngắt & nối lại để giải phóng kết nối treo
        if (self.lastPacketRecvSec > 0 && (now - self.lastPacketRecvSec) > 10.0) {
            [self setBleBadge:@"BLE: Đang nối lại..." connected:NO];
            [self.centralManager cancelPeripheralConnection:self.peripheral];
        } else {
            [self setBleBadge:self.lastBleStatusText connected:YES];
            [self startRssiTimer];
            [self.peripheral readRSSI];
            if (self.rxCharacteristic) {
                [self sendBleCommand:@"PWR:ACTIVE"];
            }
        }
    } else {
        [self setBleBadge:@"BLE: Đang quét lại..." connected:NO];
        [self startScan];
    }
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    // iOS 12 thường tự tắt WKWebView khi thiếu RAM ở nền -> tự động reload thay vì treo đen/trắng
    self.webLoaded = NO;
    [self loadLocalWebApp];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.webView.frame = self.view.bounds;
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    self.webLoaded = YES;
    [self setBleBadge:self.lastBleStatusText connected:self.lastBleConnected];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    NSString *errHtml = [NSString stringWithFormat:@"<html><body style='background:#111;color:#ff8080;font-family:sans-serif;padding:40px;'><h2>Lỗi tải giao diện</h2><p>%@</p></body></html>", error.localizedDescription ?: @"Unknown"];
    [self.webView loadHTMLString:errHtml baseURL:nil];
}

#pragma mark - WKUIDelegate (bật hộp thoại confirm/alert cho Ngủ sâu & Reset S3)

- (void)webView:(WKWebView *)webView runJavaScriptAlertPanelWithMessage:(NSString *)message initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(void))completionHandler {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Evo Neo" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        completionHandler();
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)webView:(WKWebView *)webView runJavaScriptConfirmPanelWithMessage:(NSString *)message initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(BOOL result))completionHandler {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Xác nhận" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Hủy" style:UIAlertActionStyleCancel handler:^(UIAlertAction * _Nonnull action) {
        completionHandler(NO);
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Đồng ý" style:UIAlertActionStyleDestructive handler:^(UIAlertAction * _Nonnull action) {
        completionHandler(YES);
    }]];
    [self presentViewController:alert animated:YES completion:nil];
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
        [self.webView evaluateJavaScript:js completionHandler:^(id result, NSError *error) {
            if (error && ![js hasPrefix:@"window.onBleRawChunk"]) {
                NSString *errMsg = [NSString stringWithFormat:@"JS_ERR: %@", error.localizedDescription ?: @"unknown"];
                NSString *errJS = [NSString stringWithFormat:@"window.onBleRawChunk && window.onBleRawChunk('%@');", [self escapeForJS:errMsg]];
                [self.webView evaluateJavaScript:errJS completionHandler:nil];
            }
        }];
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
    if ([command hasPrefix:@"CANLIVE:ON"]) {
        self.canLiveEnabled = YES;
    } else if ([command hasPrefix:@"CANLIVE:OFF"]) {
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

// Giới hạn tốc độ log thô (~2 lần/giây) để WKWebView trên iPad Air 1 chạy mượt, không giật lag
- (void)sendRawDebugToJS:(NSString *)raw force:(BOOL)force {
    if (!raw || raw.length == 0) return;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (!force && (now - self.lastDebugPushSec) < 0.45) return;
    self.lastDebugPushSec = now;
    NSString *snippet = raw.length > 260 ? [raw substringToIndex:260] : raw;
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

- (void)cancelFlushTimer {
    [self.flushTimer invalidate];
    self.flushTimer = nil;
}

- (void)scheduleFlushTimer {
    [self cancelFlushTimer];
    // Sau 0.35s không thấy mảnh tiếp theo của cùng seq -> tự vớt toàn bộ key hợp lệ đẩy lên màn hình
    self.flushTimer = [NSTimer scheduledTimerWithTimeInterval:0.35
                                                       target:self
                                                     selector:@selector(onFlushTimerFired)
                                                     userInfo:nil
                                                      repeats:NO];
}

- (void)onFlushTimerFired {
    self.flushTimer = nil;
    [self flushPartialFrameParts];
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
        [self cancelFlushTimer];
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
    [self cancelFlushTimer];
    self.rxCharacteristic = nil;
    [self.rxDataBuffer setLength:0];
    [self.frameDataParts removeAllObjects];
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
            NSUInteger mtuPayload = [peripheral maximumWriteValueLengthForType:CBCharacteristicWriteWithoutResponse];
            [self setBleBadge:[NSString stringWithFormat:@"BLE: Đã nối • %luB", (unsigned long)mtuPayload] connected:YES];

            // Khởi tạo phiên mượt giống Android, giãn cách 400ms giữa mỗi lệnh
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (self.peripheral && self.peripheral.state == CBPeripheralStateConnected && self.rxCharacteristic) {
                    long nowSec = (long)[[NSDate date] timeIntervalSince1970];
                    [self sendBleCommand:[NSString stringWithFormat:@"TIME:%ld", nowSec]];
                }
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (self.peripheral && self.peripheral.state == CBPeripheralStateConnected && self.rxCharacteristic) {
                    [self sendBleCommand:@"SHARE:PHONE"];
                }
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (self.peripheral && self.peripheral.state == CBPeripheralStateConnected && self.rxCharacteristic) {
                    [self sendBleCommand:@"PWR:ACTIVE"];
                }
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (self.peripheral && self.peripheral.state == CBPeripheralStateConnected && self.rxCharacteristic) {
                    [self sendBleCommand:@"CHG:SYNC"];
                }
            });
        }
    }
}

#pragma mark - Data helpers

- (NSData *)stripNullBytes:(NSData *)data {
    if (!data || data.length == 0) return [NSData data];
    const unsigned char *bytes = (const unsigned char *)data.bytes;
    NSMutableData *out = [NSMutableData dataWithCapacity:data.length];
    for (NSUInteger i = 0; i < data.length; i++) {
        if (bytes[i] != 0x00) {
            [out appendBytes:&bytes[i] length:1];
        }
    }
    return out;
}

- (NSData *)trimData:(NSData *)data {
    if (!data || data.length == 0) return [NSData data];
    const unsigned char *bytes = (const unsigned char *)data.bytes;
    NSUInteger start = 0;
    NSUInteger end = data.length;
    while (start < end && (bytes[start] == ' ' || bytes[start] == '\t' || bytes[start] == '\r' || bytes[start] == '\n')) {
        start++;
    }
    while (end > start && (bytes[end - 1] == ' ' || bytes[end - 1] == '\t' || bytes[end - 1] == '\r' || bytes[end - 1] == '\n')) {
        end--;
    }
    return [data subdataWithRange:NSMakeRange(start, end - start)];
}

- (NSString *)decodeData:(NSData *)data {
    if (!data || data.length == 0) return nil;
    NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (s) return s;
    s = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    if (s) return s;
    return [[NSString alloc] initWithData:data encoding:NSASCIIStringEncoding];
}

- (NSInteger)findByte:(unsigned char)target inData:(NSData *)data from:(NSUInteger)start {
    if (!data || start >= data.length) return -1;
    const unsigned char *bytes = (const unsigned char *)data.bytes;
    for (NSUInteger i = start; i < data.length; i++) {
        if (bytes[i] == target) return (NSInteger)i;
    }
    return -1;
}

- (BOOL)isDigitsAndCommas:(NSString *)str {
    if (!str || str.length == 0) return NO;
    for (NSUInteger i = 0; i < str.length; i++) {
        unichar ch = [str characterAtIndex:i];
        if (!((ch >= '0' && ch <= '9') || ch == ',')) return NO;
    }
    return YES;
}

- (NSString *)sanitizeJsonString:(NSString *)raw {
    if (!raw || raw.length == 0) return @"";
    NSMutableCharacterSet *badChars = [NSMutableCharacterSet controlCharacterSet];
    [badChars removeCharactersInString:@"\n\r\t"];
    NSArray<NSString *> *parts = [raw componentsSeparatedByCharactersInSet:badChars];
    NSMutableString *s = [[parts componentsJoinedByString:@""] mutableCopy];

    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@":\\s*(-?(?:nan|NaN|NAN|inf|Inf|INF|Infinity))"
                                                                        options:0
                                                                          error:nil];
    if (re) {
        [re replaceMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@":0"];
    }
    return s;
}

#pragma mark - Streaming partial key-value extractor

- (NSDictionary *)extractKeyValuesFromText:(NSString *)rawText {
    if (!rawText || rawText.length < 4 || !self.kvRegex) return @{};
    NSString *clean = [self sanitizeJsonString:rawText];
    NSMutableDictionary *extracted = [NSMutableDictionary dictionary];
    NSArray<NSTextCheckingResult *> *matches = [self.kvRegex matchesInString:clean options:0 range:NSMakeRange(0, clean.length)];
    for (NSTextCheckingResult *m in matches) {
        if (m.numberOfRanges < 3) continue;
        NSString *k = [clean substringWithRange:[m rangeAtIndex:1]];
        NSString *vStr = [clean substringWithRange:[m rangeAtIndex:2]];
        NSString *tinyJson = [NSString stringWithFormat:@"{\"%@\":%@}", k, vStr];
        NSData *tinyData = [tinyJson dataUsingEncoding:NSUTF8StringEncoding];
        if (!tinyData) continue;
        id obj = [NSJSONSerialization JSONObjectWithData:tinyData options:0 error:nil];
        if ([obj isKindOfClass:[NSDictionary class]] && obj[k]) {
            extracted[k] = obj[k];
        }
    }
    // Hỗ trợ vớt riêng mảng object "charge_history":[{...},...] từ lệnh CHG:SYNC (thẻ SD)
    NSRange chKey = [clean rangeOfString:@"\"charge_history\"\\s*:\\s*\\[" options:NSRegularExpressionSearch];
    if (chKey.location != NSNotFound) {
        NSUInteger arrStart = chKey.location + chKey.length - 1;
        NSInteger depth = 0;
        BOOL inStr = NO;
        BOOL esc = NO;
        NSUInteger arrEnd = NSNotFound;
        for (NSUInteger i = arrStart; i < clean.length; i++) {
            unichar ch = [clean characterAtIndex:i];
            if (inStr) {
                if (esc) { esc = NO; }
                else if (ch == '\\') { esc = YES; }
                else if (ch == '"') { inStr = NO; }
            } else {
                if (ch == '"') { inStr = YES; }
                else if (ch == '[') { depth++; }
                else if (ch == ']') {
                    depth--;
                    if (depth == 0) { arrEnd = i; break; }
                }
            }
        }
        if (arrEnd != NSNotFound && arrEnd > arrStart) {
            NSString *arrStr = [clean substringWithRange:NSMakeRange(arrStart, arrEnd - arrStart + 1)];
            NSData *arrData = [arrStr dataUsingEncoding:NSUTF8StringEncoding];
            if (arrData) {
                id arrObj = [NSJSONSerialization JSONObjectWithData:arrData options:0 error:nil];
                if ([arrObj isKindOfClass:[NSArray class]] && [(NSArray *)arrObj count] > 0) {
                    extracted[@"charge_history"] = arrObj;
                }
            }
        }
    }
    return extracted;
}

- (void)flushPartialFrameParts {
    if (self.frameDataParts.count == 0 || self.expectedFrameTotal <= 0) return;

    NSMutableArray<NSMutableData *> *runs = [NSMutableArray array];
    NSMutableData *currentRun = nil;
    for (NSInteger i = 0; i < self.expectedFrameTotal; i++) {
        NSData *part = self.frameDataParts[@(i)];
        if (part) {
            if (!currentRun) {
                currentRun = [NSMutableData data];
                [runs addObject:currentRun];
            }
            [currentRun appendData:part];
        } else {
            currentRun = nil;
        }
    }

    NSMutableDictionary *extracted = [NSMutableDictionary dictionary];
    for (NSData *runData in runs) {
        NSString *runStr = [self decodeData:runData];
        if (!runStr || runStr.length < 4) continue;
        [extracted addEntriesFromDictionary:[self extractKeyValuesFromText:runStr]];
    }

    if (extracted.count > 0) {
        self.partialFrameCount++;
        [self sendDictionaryToJS:extracted];
    }
}

- (void)sendDictionaryToJS:(NSDictionary *)dict {
    if (!dict || dict.count == 0) return;

    // Đã bỏ hẳn CAN Live Stream: loại bỏ can_frames ngay tầng native để app luôn mượt & không nháy!
    NSMutableDictionary *telemetryOnly = [dict mutableCopy];
    [telemetryOnly removeObjectForKey:@"can_frames"];

    if (telemetryOnly.count == 0) return;

    NSError *serErr = nil;
    NSData *canonicalData = [NSJSONSerialization dataWithJSONObject:telemetryOnly options:0 error:&serErr];
    if (serErr || !canonicalData) return;
    NSString *canonicalJson = [[NSString alloc] initWithData:canonicalData encoding:NSUTF8StringEncoding];
    if (!canonicalJson) return;
    NSString *js = [NSString stringWithFormat:@"window.updateTelemetry && window.updateTelemetry(%@);", canonicalJson];
    [self evalJS:js];
}

#pragma mark - JSON forwarding & chunk reassembly

- (void)forwardJsonLine:(NSString *)jsonLine {
    NSString *trimmed = [jsonLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length < 2) return;

    NSRange firstBrace = [trimmed rangeOfString:@"{"];
    NSRange lastBrace = [trimmed rangeOfString:@"}" options:NSBackwardsSearch];
    if (firstBrace.location == NSNotFound || lastBrace.location == NSNotFound || lastBrace.location <= firstBrace.location) {
        return;
    }
    NSString *jsonOnly = [trimmed substringWithRange:NSMakeRange(firstBrace.location, lastBrace.location - firstBrace.location + 1)];
    NSString *cleanJson = [self sanitizeJsonString:jsonOnly];
    NSData *jsonData = [cleanJson dataUsingEncoding:NSUTF8StringEncoding];
    if (!jsonData) return;

    NSError *jsonErr = nil;
    id parsedObj = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:&jsonErr];
    if (jsonErr || ![parsedObj isKindOfClass:[NSDictionary class]]) {
        self.jsonInvalidCount++;
        NSDictionary *salvaged = [self extractKeyValuesFromText:cleanJson];
        if (salvaged.count > 0) {
            self.partialFrameCount++;
            [self sendDictionaryToJS:salvaged];
        }
        return;
    }

    self.assembledFrameCount++;
    [self sendDictionaryToJS:(NSDictionary *)parsedObj];
}

- (void)assembleChunkWithSeq:(NSInteger)seq index:(NSInteger)idx total:(NSInteger)total payloadData:(NSData *)payloadData {
    if (total <= 0 || total > 128 || idx < 0 || idx >= total) return;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];

    // Khi sang gói mới mà gói cũ bị thiếu mảnh -> vớt toàn bộ key hợp lệ của gói cũ đúng 1 lần
    if (seq != self.currentFrameSeq || total != self.expectedFrameTotal || (now - self.lastFrameStartSec) > 3.0) {
        [self cancelFlushTimer];
        if (self.frameDataParts.count > 0) {
            [self flushPartialFrameParts];
        }
        self.currentFrameSeq = seq;
        self.expectedFrameTotal = total;
        self.lastFrameStartSec = now;
        [self.frameDataParts removeAllObjects];
    }

    self.frameDataParts[@(idx)] = payloadData ?: [NSData data];

    if ((NSInteger)self.frameDataParts.count == self.expectedFrameTotal) {
        [self cancelFlushTimer];
        NSMutableData *assembled = [NSMutableData data];
        BOOL complete = YES;
        for (NSInteger i = 0; i < self.expectedFrameTotal; i++) {
            NSData *part = self.frameDataParts[@(i)];
            if (!part) {
                complete = NO;
                break;
            }
            [assembled appendData:part];
        }
        [self.frameDataParts removeAllObjects];
        self.currentFrameSeq = -1;
        self.expectedFrameTotal = 0;

        if (complete) {
            NSString *fullStr = [self decodeData:assembled];
            if (fullStr) {
                [self forwardJsonLine:fullStr];
            }
        }
    } else {
        // Debounce 0.35s: không cần chờ CAN Live hay gói tiếp theo, tự vớt mượt 1 lần duy nhất
        [self scheduleFlushTimer];
    }
}

- (BOOL)processPacketImmediateData:(NSData *)rawData {
    NSData *clean = [self trimData:rawData];
    if (clean.length == 0) return YES;

    const unsigned char *bytes = (const unsigned char *)clean.bytes;

    // 1. Định dạng F|seq|idx/total|payload
    if (clean.length > 6 && bytes[0] == 'F' && bytes[1] == '|') {
        NSInteger s2 = [self findByte:'|' inData:clean from:2];
        NSInteger s3 = (s2 > 0) ? [self findByte:'|' inData:clean from:(NSUInteger)(s2 + 1)] : -1;
        if (s2 > 2 && s3 > s2 + 1) {
            NSString *seqStr = [self decodeData:[clean subdataWithRange:NSMakeRange(2, (NSUInteger)(s2 - 2))]];
            NSString *partStr = [self decodeData:[clean subdataWithRange:NSMakeRange((NSUInteger)(s2 + 1), (NSUInteger)(s3 - s2 - 1))]];
            NSRange slash = [partStr rangeOfString:@"/"];
            if (slash.location != NSNotFound) {
                NSInteger seq = [seqStr integerValue];
                NSInteger idx = [[partStr substringToIndex:slash.location] integerValue];
                NSInteger total = [[partStr substringFromIndex:slash.location + 1] integerValue];
                NSData *payloadData = [clean subdataWithRange:NSMakeRange((NSUInteger)(s3 + 1), clean.length - (NSUInteger)(s3 + 1))];
                [self assembleChunkWithSeq:seq index:idx total:total payloadData:payloadData];
                return YES;
            }
        }
        return NO;
    }

    // 2. JSON trực tiếp trọn vẹn: {...}
    if (bytes[0] == '{' && bytes[clean.length - 1] == '}') {
        NSString *jsonStr = [self decodeData:clean];
        if (jsonStr) {
            [self forwardJsonLine:jsonStr];
            return YES;
        }
    }

    // 3. Định dạng seq,idx,total|payload
    NSInteger pipeIdx = [self findByte:'|' inData:clean from:1];
    if (pipeIdx > 0 && pipeIdx <= 20) {
        NSString *header = [self decodeData:[clean subdataWithRange:NSMakeRange(0, (NSUInteger)pipeIdx)]];
        if ([self isDigitsAndCommas:header]) {
            NSArray<NSString *> *parts = [header componentsSeparatedByString:@","];
            if (parts.count == 3) {
                NSInteger seq = [parts[0] integerValue];
                NSInteger idx = [parts[1] integerValue];
                NSInteger total = [parts[2] integerValue];
                if (total > 0 && total <= 128 && idx >= 0 && idx < total) {
                    NSData *payloadData = [clean subdataWithRange:NSMakeRange((NSUInteger)(pipeIdx + 1), clean.length - (NSUInteger)(pipeIdx + 1))];
                    [self assembleChunkWithSeq:seq index:idx total:total payloadData:payloadData];
                    return YES;
                }
            }
        }
    }

    return NO;
}

- (void)peripheral:(CBPeripheral *)peripheral didUpdateValueForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
    if (error || !characteristic.value || characteristic.value.length == 0) return;

    NSData *cleanChunk = [self stripNullBytes:characteristic.value];
    if (cleanChunk.length == 0) return;

    self.lastPacketRecvSec = [[NSDate date] timeIntervalSince1970];
    if (self.inBackground) return;
    self.rawNotifyCount++;
    NSString *preview = [self decodeData:cleanChunk] ?: @"<binary>";
    NSString *dbg = [NSString stringWithFormat:@"[#%lu | %luB | đủ=%lu | vớt=%lu] %@",
                     (unsigned long)self.rawNotifyCount,
                     (unsigned long)cleanChunk.length,
                     (unsigned long)self.assembledFrameCount,
                     (unsigned long)self.partialFrameCount,
                     preview];
    BOOL isInteresting = ([preview rangeOfString:@"charge_history" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                          [preview rangeOfString:@"CHG" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                          [preview rangeOfString:@"HIST" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                          [preview rangeOfString:@".csv" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                          [preview rangeOfString:@"ERR" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                          [preview rangeOfString:@"|" options:0].location == NSNotFound);

    [self sendRawDebugToJS:dbg force:(self.rawNotifyCount <= 3 || isInteresting)];

    if ([self findByte:'\n' inData:cleanChunk from:0] < 0) {
        if ([self processPacketImmediateData:cleanChunk]) {
            return;
        }
    }

    [self.rxDataBuffer appendData:cleanChunk];
    NSInteger nlIdx;
    while ((nlIdx = [self findByte:'\n' inData:self.rxDataBuffer from:0]) >= 0) {
        NSData *lineData = [self.rxDataBuffer subdataWithRange:NSMakeRange(0, (NSUInteger)nlIdx)];
        [self.rxDataBuffer replaceBytesInRange:NSMakeRange(0, (NSUInteger)nlIdx + 1) withBytes:NULL length:0];
        [self processPacketImmediateData:lineData];
    }

    NSData *bufTrim = [self trimData:self.rxDataBuffer];
    if (bufTrim.length >= 2) {
        const unsigned char *b = (const unsigned char *)bufTrim.bytes;
        if (b[0] == '{' && b[bufTrim.length - 1] == '}') {
            NSString *jsonStr = [self decodeData:bufTrim];
            if (jsonStr) {
                [self forwardJsonLine:jsonStr];
                [self.rxDataBuffer setLength:0];
            }
        }
    }

    if (self.rxDataBuffer.length > 16384) {
        [self.rxDataBuffer setLength:0];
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
