#import "GoodSleepTestPlugin.h"
#import "ContecBluetoothSDK.h"
#import <CoreBluetooth/CoreBluetooth.h>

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
@property(nonatomic, assign) NSInteger batteryRequestToken;
@property(nonatomic, assign) BOOL isConnected;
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

  instance.c_SDK = [[ContecBluetoothSDK alloc] init];
  instance.c_SDK.delegate = instance;
  instance.devices = [NSMutableArray array];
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

- (FlutterError *)onListenWithArguments:(id)arguments
                              eventSink:(FlutterEventSink)events {
  self.eventSink = events;
  return nil;
}

- (FlutterError *)onCancelWithArguments:(id)arguments {
  self.eventSink = nil;
  return nil;
}

- (void)handleMethodCall:(FlutterMethodCall *)call
                  result:(FlutterResult)result {
  self.pendingResult = result;
  NSString *method = call.method;

  if ([method isEqualToString:@"startSearch"]) {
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
    if (self.connectingPeripheral) {
      [self.c_SDK peripheral:self.connectingPeripheral
          startReceiveRealtimeDataWithType:SpO2RealTimeDatatype_Value |
                                           SpO2RealTimeDatatype_Wave];
    }
    result(@"Okk");
  } else if ([method isEqualToString:@"stopRealtimeData"]) {
    if (self.connectingPeripheral) {
      [self.c_SDK endReceiveRealtimeDataWithPeripheral:self.connectingPeripheral];
    }
    result(@"Realtime Recording Stopped");
  } else if ([method isEqualToString:@"getBattery"]) {
    // Match sleepcareflutter: query SDK, reply from contec_getOperateResult.
    if (self.pendingResult == result) {
      self.pendingResult = nil;
    }
    [self queryBatteryWithResult:result];
  } else if ([method isEqualToString:@"deleteData"]) {
    if (self.connectingPeripheral) {
      [self.c_SDK peripheral:self.connectingPeripheral
                  deleteData:DeleteParameter_SpO2];
    }
    result(@"Data Deleted Successfully");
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
}

- (void)contec_getOperateResult:(NSDictionary *)dicOperateResult {
  // Sleepcare iOS: BatteryPower key from queryBatteryPowerFromPeripheral.
  if (!self.batteryResult) return;
  if (dicOperateResult[@"BatteryPower"] == nil) return;
  [self completeBatteryResult:dicOperateResult[@"BatteryPower"]];
}

- (void)contec_getError:(NSDictionary *)dicError {
  [self failBatteryResult:@"Get Battery Failed"];
  [self.methodChannel invokeMethod:@"CONNECT-ERROR"
                         arguments:[dicError description]];
}

#pragma mark - ContecBluetoothDelegate (realtime)

- (void)contec_receivedRealtimeValueData:(NSDictionary *)valueDic {
  if (!self.eventSink) return;
  NSString *oxyData = valueDic[@"oxygen"];
  NSString *pulseData = valueDic[@"pulse"];
  self.eventSink(
      [NSString stringWithFormat:@"spo2Data,%@,%@", oxyData, pulseData]);
}

- (void)contec_receivedRealtimeWaveData:(NSDictionary *)waveDic {
  if (!self.eventSink) return;
  NSString *waveData = waveDic[@"pulseWave"];
  self.eventSink([NSString stringWithFormat:@"waveData,%@", waveData]);
  // Contec SDK puts probe/finger flag in "state" (legacy Sleepcare used the same key).
  id state = waveDic[@"state"];
  if (state != nil) {
    self.eventSink([NSString stringWithFormat:@"fingerOut,%@", state]);
  }
}

@end
