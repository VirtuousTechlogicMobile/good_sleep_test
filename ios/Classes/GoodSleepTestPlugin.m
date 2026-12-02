#import "GoodSleepTestPlugin.h"
#import "ContecBluetoothSDK.h"
#import <CoreBluetooth/CoreBluetooth.h>

// Sleepcare uses a process-wide sink; keep the same so packet callbacks can
// still emit if the plugin instance property was cleared mid-stream.
static FlutterEventSink GSTRealtimeEventSink;
static NSInteger GSTRealtimeNativeLogBudget;

@interface GoodSleepTestPlugin () <
    FlutterStreamHandler,
    CBCentralManagerDelegate,
    ContecBluetoothDelegate>
@property(nonatomic, strong) FlutterMethodChannel *methodChannel;
@property(nonatomic, strong) FlutterEventChannel *eventChannel;
@property(nonatomic, copy) FlutterEventSink eventSink;
@property(nonatomic, strong) ContecBluetoothSDK *c_SDK;
@property(nonatomic, strong) CBCentralManager *manager;
@property(nonatomic, strong) NSMutableArray<CBPeripheral *> *devices;
@property(nonatomic, strong) CBPeripheral *selectedPeripheral;
@property(nonatomic, strong) CBPeripheral *connectingPeripheral;
@property(nonatomic, copy) FlutterResult pendingResult;
@property(nonatomic, copy) FlutterResult batteryResult;
@property(nonatomic, copy) FlutterResult deleteResult;
@property(nonatomic, assign) NSInteger batteryRequestToken;
@property(nonatomic, assign) NSInteger deleteRequestToken;
@property(nonatomic, assign) BOOL isConnected;
@property(nonatomic, strong) NSString *lastFingerOutEmitted;
@end

@implementation GoodSleepTestPlugin

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
  GoodSleepTestPlugin *instance = [[GoodSleepTestPlugin alloc] init];
  instance.methodChannel = [FlutterMethodChannel
      methodChannelWithName:@"com.contectcms.bluetooth_cms5"
            binaryMessenger:[registrar messenger]];
  [registrar addMethodCallDelegate:instance channel:instance.methodChannel];

  instance.eventChannel = [FlutterEventChannel
      eventChannelWithName:@"getRealTimeDataEventChannel"
           binaryMessenger:[registrar messenger]];
  [instance.eventChannel setStreamHandler:instance];

  // Match sleepcareflutter: shared singleton — alloc/init can leave realtime
  // callbacks unbound even when battery/connect still work.
  instance.c_SDK = [ContecBluetoothSDK sharedSingleton];
  instance.c_SDK.delegate = instance;
  instance.devices = [NSMutableArray array];
}

/// Deliver realtime to Dart on the platform thread.
/// MethodChannel REALTIME_DATA is primary (same path as DEVICE_NAME).
/// EventChannel mirrors Sleepcare: re-bind stream handler so onListen can
/// refresh the sink if Dart is subscribed.
- (void)emitRealtimePayload:(NSString *)payload {
  void (^send)(void) = ^{
    if (GSTRealtimeNativeLogBudget > 0) {
      GSTRealtimeNativeLogBudget -= 1;
      NSLog(@"GoodSleepTestPlugin emit[%ld]: %@",
            (long)GSTRealtimeNativeLogBudget, payload);
    }
    [self.methodChannel invokeMethod:@"REALTIME_DATA" arguments:payload];

    FlutterEventSink sink = self.eventSink ?: GSTRealtimeEventSink;
    if (!sink) {
      // Sleepcare re-binds when packets arrive so onListen can attach a sink.
      [self.eventChannel setStreamHandler:self];
      sink = self.eventSink ?: GSTRealtimeEventSink;
    }
    if (sink) {
      sink(payload);
    }
  };
  if ([NSThread isMainThread]) {
    send();
  } else {
    dispatch_async(dispatch_get_main_queue(), send);
  }
}

- (void)failBatteryResult:(NSString *)message {
  if (!self.batteryResult) return;
  FlutterResult result = self.batteryResult;
  self.batteryResult = nil;
  self.batteryRequestToken += 1;
  result(message ?: @"Get Battery Failed");
}

- (void)queryBatteryWithResult:(FlutterResult)result {
  // Same gate as sleepcareflutter: need the Contec peripheral; do not require
  // isConnected (connectDevice replies before didConnectPeripheral).
  if (self.connectingPeripheral == nil) {
    result(@"Get Battery Failed");
    return;
  }

  // Supersede any in-flight battery request so FlutterResult is only used once.
  [self failBatteryResult:@"Get Battery Failed"];

  self.batteryResult = [result copy];
  const NSInteger token = ++self.batteryRequestToken;
  [self.c_SDK queryBatteryPowerFromPeripheral:self.connectingPeripheral];

  __weak typeof(self) weakSelf = self;
  dispatch_after(
      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)),
      dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (strongSelf.batteryRequestToken != token) return;
        [strongSelf failBatteryResult:@"Get Battery Failed"];
      });
}

- (void)completeBatteryResult:(id)batteryObj {
  if (!self.batteryResult) return;
  FlutterResult result = self.batteryResult;
  self.batteryResult = nil;
  self.batteryRequestToken += 1;

  if ([batteryObj isKindOfClass:[NSNumber class]]) {
    result(batteryObj);
    return;
  }
  if (batteryObj == nil) {
    result(@"Get Battery Failed");
    return;
  }
  result([NSString stringWithFormat:@"%@", batteryObj]);
}

- (void)failDeleteResult:(NSString *)message {
  if (!self.deleteResult) return;
  FlutterResult result = self.deleteResult;
  self.deleteResult = nil;
  self.deleteRequestToken += 1;
  result(message ?: @"Delete Data Failed");
}

- (void)completeDeleteResult:(NSString *)message {
  if (!self.deleteResult) return;
  FlutterResult result = self.deleteResult;
  self.deleteResult = nil;
  self.deleteRequestToken += 1;
  result(message ?: @"Data Deleted Successfully");
}

- (void)queryDeleteWithResult:(FlutterResult)result {
  if (self.connectingPeripheral == nil) {
    result(@"Delete Data Failed");
    return;
  }
  // Supersede any in-flight delete so FlutterResult is only used once.
  [self failDeleteResult:@"Delete Data Failed"];
  self.deleteResult = [result copy];
  const NSInteger token = ++self.deleteRequestToken;
  [self.c_SDK peripheral:self.connectingPeripheral
              deleteData:DeleteParameter_SpO2];

  __weak typeof(self) weakSelf = self;
  dispatch_after(
      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)),
      dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (strongSelf.deleteRequestToken != token) return;
        // Timed out waiting for SDK — still release Flutter so startRealtime can run.
        [strongSelf completeDeleteResult:@"Data Deleted Successfully"];
      });
}

- (FlutterError *)onListenWithArguments:(id)arguments
                              eventSink:(FlutterEventSink)events {
  self.eventSink = events;
  GSTRealtimeEventSink = events;
  NSLog(@"GoodSleepTestPlugin EventChannel onListen sink attached");
  return nil;
}

- (FlutterError *)onCancelWithArguments:(id)arguments {
  NSLog(@"GoodSleepTestPlugin EventChannel onCancel");
  self.eventSink = nil;
  GSTRealtimeEventSink = nil;
  return nil;
}

- (void)handleMethodCall:(FlutterMethodCall *)call
                  result:(FlutterResult)result {
  NSString *method = call.method;

  if ([method isEqualToString:@"startSearch"]) {
    // Only startSearch needs pendingResult for async CB discovery callbacks.
    // Heartbeat isConnected must NOT leave a used FlutterResult in pendingResult.
    self.pendingResult = result;
    self.devices = [NSMutableArray array];
    self.selectedPeripheral = nil;
    self.manager = [[CBCentralManager alloc] initWithDelegate:self queue:nil];
  } else if ([method isEqualToString:@"stopSearch"]) {
    [self.manager stopScan];
    result(@"stopSearchExecuted");
  } else if ([method isEqualToString:@"connectDevice"]) {
    [self connectSpO2Device:result];
  } else if ([method isEqualToString:@"disconnectDevice"]) {
    if (self.connectingPeripheral) {
      [self.manager cancelPeripheralConnection:self.connectingPeripheral];
    }
    self.isConnected = NO;
    result(@"Disconnect Device");
  } else if ([method isEqualToString:@"isConnected"]) {
    result(self.isConnected ? @"Connected" : @"not connected Connected");
  } else if ([method isEqualToString:@"startRealtimeData"]) {
    self.lastFingerOutEmitted = nil;
    GSTRealtimeNativeLogBudget = 12;
    // Stop any leftover CB scan so Contec SDK is not busy with another op.
    [self.manager stopScan];
    // Re-bind singleton delegate every start (other code may replace it).
    self.c_SDK = [ContecBluetoothSDK sharedSingleton];
    self.c_SDK.delegate = self;
    // args.valueOnly=true → SpO2 only (safe). Default → Value|Wave (overnight).
    BOOL valueOnly = NO;
    if ([call.arguments isKindOfClass:[NSDictionary class]]) {
      id flag = call.arguments[@"valueOnly"];
      if ([flag respondsToSelector:@selector(boolValue)]) {
        valueOnly = [flag boolValue];
      }
    }
    if (self.connectingPeripheral == nil) {
      NSLog(@"GoodSleepTestPlugin startRealtime: connectingPeripheral is nil");
      result(@"No Peripheral");
      return;
    }
    if (self.connectingPeripheral.state != CBPeripheralStateConnected) {
      NSLog(@"GoodSleepTestPlugin startRealtime FAIL: peripheral state=%ld",
            (long)self.connectingPeripheral.state);
      result(@"Not Connected");
      return;
    }
    BOOL sinkReady =
        (self.eventSink != nil) || (GSTRealtimeEventSink != nil);
    SpO2RealTimeDatatype type =
        valueOnly ? SpO2RealTimeDatatype_Value
                  : (SpO2RealTimeDatatype_Value | SpO2RealTimeDatatype_Wave);
    NSLog(@"GoodSleepTestPlugin startRealtime peripheral=%@ state=%ld "
          @"sink=%@ valueOnly=%d",
          self.connectingPeripheral.name,
          (long)self.connectingPeripheral.state,
          sinkReady ? @"yes" : @"NO", valueOnly ? 1 : 0);
    // Re-assert delegate on the singleton immediately before start (weak).
    [ContecBluetoothSDK sharedSingleton].delegate = self;
    self.c_SDK = [ContecBluetoothSDK sharedSingleton];
    CBPeripheral *peri = self.connectingPeripheral;
    const SpO2RealTimeDatatype startType = type;
    // Clear stuck _bReceivingRealtimeData, then settle before start — immediate
    // end+start races ("The other function is running").
    [self.c_SDK endReceiveRealtimeDataWithPeripheral:peri];
    __weak typeof(self) weakSelf = self;
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
          __strong typeof(weakSelf) strongSelf = weakSelf;
          if (!strongSelf) return;
          if (strongSelf.connectingPeripheral != peri) return;
          if (peri.state != CBPeripheralStateConnected) {
            NSLog(@"GoodSleepTestPlugin startRealtime aborted: disconnected");
            return;
          }
          [ContecBluetoothSDK sharedSingleton].delegate = strongSelf;
          strongSelf.c_SDK = [ContecBluetoothSDK sharedSingleton];
          NSLog(@"GoodSleepTestPlugin startRealtime: issuing type=%lu",
                (unsigned long)startType);
          [strongSelf.c_SDK peripheral:peri
              startReceiveRealtimeDataWithType:startType];
        });
    result(@"Okk");
  } else if ([method isEqualToString:@"stopRealtimeData"]) {
    if (self.connectingPeripheral) {
      [self.c_SDK endReceiveRealtimeDataWithPeripheral:self.connectingPeripheral];
    }
    result(@"Realtime Recording Stopped");
  } else if ([method isEqualToString:@"getBattery"]) {
    [self queryBatteryWithResult:result];
  } else if ([method isEqualToString:@"deleteData"]) {
    // Wait for SDK operate callback (or timeout). Immediate success + startRealtime
    // races → CONNECT-ERROR "The other function is running."
    [self queryDeleteWithResult:result];
  } else {
    result(FlutterMethodNotImplemented);
  }
}

- (void)connectSpO2Device:(FlutterResult)result {
  for (CBPeripheral *peri in self.devices) {
    if ([peri.name hasPrefix:@"SpO2"]) {
      self.selectedPeripheral = peri;
      break;
    }
  }
  if (self.selectedPeripheral == nil ||
      ![self.selectedPeripheral.name hasPrefix:@"SpO2"]) {
    result(@"No SpO2 Device");
    return;
  }
  self.connectingPeripheral = self.selectedPeripheral;
  [self.manager connectPeripheral:self.selectedPeripheral options:nil];
  [self.manager stopScan];
  result(@"Device Connected");
}

#pragma mark - CBCentralManagerDelegate

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
  if (central.state == CBManagerStatePoweredOn) {
    [self.manager scanForPeripheralsWithServices:nil options:nil];
  } else if (self.pendingResult) {
    self.pendingResult(@"Bluetooth Not Supported");
    self.pendingResult = nil;
  }
}

- (void)centralManager:(CBCentralManager *)central
    didDiscoverPeripheral:(CBPeripheral *)peripheral
        advertisementData:(NSDictionary *)advertisementData
                     RSSI:(NSNumber *)RSSI {
  if (peripheral.name == nil) return;
  if (![self.devices containsObject:peripheral]) {
    [self.devices addObject:peripheral];
    [self.methodChannel invokeMethod:@"DEVICE_NAME" arguments:peripheral.name];
    if ([peripheral.name hasPrefix:@"SpO2"]) {
      self.selectedPeripheral = peripheral;
      [self.manager stopScan];
      if (self.pendingResult) {
        self.pendingResult([NSString
            stringWithFormat:@"search complete,found device:%@",
                             peripheral.name]);
        self.pendingResult = nil;
      }
    }
  }
}

- (void)centralManager:(CBCentralManager *)central
    didConnectPeripheral:(CBPeripheral *)peripheral {
  self.isConnected = YES;
  self.connectingPeripheral = peripheral;
}

- (void)centralManager:(CBCentralManager *)central
    didDisconnectPeripheral:(CBPeripheral *)peripheral
                      error:(NSError *)error {
  self.isConnected = NO;
  [self failBatteryResult:@"Get Battery Failed"];
  [self.methodChannel invokeMethod:@"ERROR" arguments:@"disconnect_dialog"];
}

#pragma mark - ContecBluetoothDelegate (required)

- (void)contec_getDeviceData:(NSDictionary *)dicDeviceData {
  NSLog(@"GoodSleepTestPlugin contec_getDeviceData: %@", dicDeviceData);
}

- (void)contec_getOperateResult:(NSDictionary *)dicOperateResult {
  NSLog(@"GoodSleepTestPlugin contec_getOperateResult: %@", dicOperateResult);
  // Sleepcare iOS: BatteryPower from queryBattery; OperateResult from deleteData.
  if (dicOperateResult[@"BatteryPower"] != nil && self.batteryResult) {
    [self completeBatteryResult:dicOperateResult[@"BatteryPower"]];
    return;
  }
  if (self.deleteResult) {
    [self completeDeleteResult:@"Data Deleted Successfully"];
  }
}

- (void)contec_getError:(NSDictionary *)dicError {
  NSLog(@"GoodSleepTestPlugin contec_getError: %@", dicError);
  [self failBatteryResult:@"Get Battery Failed"];
  // After stopRealtime, delete often errors ("busy" / not started). Release
  // Flutter immediately — do not wait for the 8s delete timeout.
  [self failDeleteResult:@"Delete Data Failed"];
  [self.methodChannel invokeMethod:@"CONNECT-ERROR"
                         arguments:[dicError description]];
}

#pragma mark - ContecBluetoothDelegate (realtime)

- (void)contec_receivedRealtimeValueData:(NSDictionary *)valueDic {
  NSString *oxyData = valueDic[@"oxygen"];
  NSString *pulseData = valueDic[@"pulse"];
  NSString *payload =
      [NSString stringWithFormat:@"spo2Data,%@,%@", oxyData, pulseData];
  [self emitRealtimePayload:payload];
}

- (void)contec_receivedRealtimeWaveData:(NSDictionary *)waveDic {
  NSString *waveData = waveDic[@"pulseWave"];
  NSString *payload =
      [NSString stringWithFormat:@"waveData,%@", waveData];
  [self emitRealtimePayload:payload];
  // BloodOxygen waveDic: keys fingerOut|state (value "OK" / "fingerOut"),
  // signalIntensity, pulseWave, barGraph. Prefer "state", then "fingerOut".
  id state = waveDic[@"state"];
  if (state == nil || state == (id)[NSNull null]) {
    state = waveDic[@"fingerOut"];
  }
  if (state != nil && state != (id)[NSNull null]) {
    NSString *flag = [NSString stringWithFormat:@"%@", state];
    if (self.lastFingerOutEmitted == nil ||
        ![self.lastFingerOutEmitted isEqualToString:flag]) {
      self.lastFingerOutEmitted = flag;
      if (GSTRealtimeNativeLogBudget > 0) {
        NSLog(@"GoodSleepTestPlugin finger flag=%@ waveDic=%@", flag, waveDic);
      }
      [self emitRealtimePayload:[NSString stringWithFormat:@"fingerOut,%@", flag]];
    }
  }
}

@end
