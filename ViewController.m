#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <CoreBluetooth/CoreBluetooth.h>

static NSString *const kDeviceName  = @"EvoNeo-BMS";
static NSString *const kServiceUUID = @"6E400001-B5A3-F393-E0A9-E50E24DCCA9E";
static NSString *const kRxCharUUID  = @"6E400002-B5A3-F393-E0A9-E50E24DCCA9E";
static NSString *const kTxCharUUID  = @"6E400003-B5A3-F393-E0A9-E50E24DCCA9E";

@interface ViewController : UIViewController <WKScriptMessageHandler, CBCentralManagerDelegate, CBPeripheralDelegate>
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, strong) CBCentralManager *centralManager;
@property (nonatomic, strong) CBPeripheral *peripheral;
@property (nonatomic, strong) NSMutableString *rxBuffer;
@end

@implementation ViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:5/255.0 green:6/255.0 blue:8/255.0 alpha:1.0];
    self.rxBuffer = [NSMutableString string];

    WKWebViewConfiguration *config = [[WKWebViewConfiguration alloc] init];
    [config.userContentController addScriptMessageHandler:self name:@"bleConnect"];

    self.webView = [[WKWebView alloc] initWithFrame:self.view.bounds configuration:config];
    self.webView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.webView.opaque = NO;
    self.webView.backgroundColor = [UIColor clearColor];
    self.webView.scrollView.bounces = NO;
    [self.view addSubview:self.webView];

    NSURL *wwwURL = [[NSBundle mainBundle].resourceURL URLByAppendingPathComponent:@"www"];
    NSURL *indexURL = [wwwURL URLByAppendingPathComponent:@"index.html"];
    [self.webView loadFileURL:indexURL allowingReadAccessToURL:wwwURL];

    self.centralManager = [[CBCentralManager alloc] initWithDelegate:self queue:nil];
}

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    if ([message.name isEqualToString:@"bleConnect"]) {
        [self startScan];
    }
}

- (void)setBleBadge:(NSString *)text connected:(BOOL)connected {
    NSString *js = [NSString stringWithFormat:@"window.updateBleStatus('%@', %@);", text, connected ? @"true" : @"false"];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.webView evaluateJavaScript:js completionHandler:nil];
    });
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
        [self setBleBadge:@"BLE: Đang tắt" connected:NO];
    }
}

- (void)centralManager:(CBCentralManager *)central didDiscoverPeripheral:(CBPeripheral *)peripheral advertisementData:(NSDictionary *)advertisementData RSSI:(NSNumber *)RSSI {
    NSString *name = peripheral.name ?: advertisementData[CBAdvertisementDataLocalNameKey];
    if ([name isEqualToString:kDeviceName] || peripheral.name == nil) {
        self.peripheral = peripheral;
        self.peripheral.delegate = self;
        [central stopScan];
        [self setBleBadge:@"BLE: Đang nối..." connected:NO];
        [central connectPeripheral:peripheral options:nil];
    }
}

- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)peripheral {
    [self setBleBadge:@"BLE: Đã nối" connected:YES];
    [peripheral discoverServices:@[[CBUUID UUIDWithString:kServiceUUID]]];
}

- (void)centralManager:(CBCentralManager *)central didDisconnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
    [self setBleBadge:@"BLE: Mất kết nối" connected:NO];
    [self startScan];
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
        }
    }
}

- (void)peripheral:(CBPeripheral *)peripheral didUpdateValueForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
    if (!characteristic.value) return;
    NSString *chunk = [[NSString alloc] initWithData:characteristic.value encoding:NSUTF8StringEncoding];
    if (!chunk) return;

    [self.rxBuffer appendString:chunk];
    NSRange newlineRange;
    while ((newlineRange = [self.rxBuffer rangeOfString:@"\n"]).location != NSNotFound) {
        NSString *line = [self.rxBuffer substringToIndex:newlineRange.location];
        [self.rxBuffer deleteCharactersInRange:NSMakeRange(0, newlineRange.location + 1)];
        line = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

        if ([line hasPrefix:@"{"] && [line hasSuffix:@"}"]) {
            NSString *escaped = [line stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
            escaped = [escaped stringByReplacingOccurrencesOfString:@"'" withString:@"\\'"];
            NSString *js = [NSString stringWithFormat:@"window.updateTelemetry('%@');", escaped];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.webView evaluateJavaScript:js completionHandler:nil];
            });
        }
    }
    if (self.rxBuffer.length > 4096) {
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
