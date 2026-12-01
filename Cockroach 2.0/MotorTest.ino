#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>

// L298N Motor Pins
const int ENA_PIN = 3;
const int IN1_PIN = 4;
const int IN2_PIN = 5;

const int IN3_PIN = 6;
const int IN4_PIN = 7;
const int ENB_PIN = 8;

// 4 Ultrasonic Sensors (HC-SR04) on safe ESP32-S3 GPIOs outside 4-17
struct UltrasonicPinPair {
  const char* label;
  int trigPin;
  int echoPin;
};

const UltrasonicPinPair US_SENSORS[4] = {
  { "F",  1,  2 }, // Front
  { "R", 42, 41 }, // Right
  { "B", 40, 39 }, // Back
  { "L", 18, 21 }  // Left
};

const float STOP_DISTANCE_CM = 20.0;

// Nordic UART Service (BLE 5.0 - ESP32-S3)
#define SERVICE_UUID "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
#define RX_UUID      "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"
#define TX_UUID      "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"

BLECharacteristic* pTxChar = nullptr;
volatile bool bleConnected = false;
String bleCmdPending = "";
volatile bool bleHasCmd = false;
bool autoMode = false;

void sendReply(const String& msg) {
  Serial.println(msg);
  if (pTxChar) {
    String out = msg + "\n";
    pTxChar->setValue(out);
    if (bleConnected) {
      pTxChar->notify();
    }
  }
}

void setMotors(int in1, int in2, int in3, int in4) {
  digitalWrite(IN1_PIN, in1);
  digitalWrite(IN2_PIN, in2);
  digitalWrite(IN3_PIN, in3);
  digitalWrite(IN4_PIN, in4);
}

float readSingleDistanceCm(int index) {
  const int trig = US_SENSORS[index].trigPin;
  const int echo = US_SENSORS[index].echoPin;

  digitalWrite(trig, LOW);
  delayMicroseconds(2);
  digitalWrite(trig, HIGH);
  delayMicroseconds(10);
  digitalWrite(trig, LOW);

  unsigned long duration = pulseIn(echo, HIGH, 25000UL);
  if (duration == 0) return -1.0f;
  return (duration * 0.0343f) * 0.5f;
}

String formatAllDistances() {
  String line = "DIST:";
  for (int i = 0; i < 4; ++i) {
    float d = readSingleDistanceCm(i);
    line += " ";
    line += US_SENSORS[i].label;
    line += "=";
    if (d < 0) {
      line += "--";
    } else {
      line += String(d, 1) + "cm";
    }
    if (i < 3) delay(20); // Short gap to avoid acoustic crosstalk between sensors
  }
  return line;
}

class ServerCB : public BLEServerCallbacks {
  void onConnect(BLEServer* s) override {
    (void)s;
    bleConnected = true;
    Serial.println("[BLE] Laptop connected!");
  }
  void onDisconnect(BLEServer* s) override {
    bleConnected = false;
    Serial.println("[BLE] Disconnected. Advertising...");
    s->startAdvertising();
  }
};

class RxCB : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic* c) override {
    String val = c->getValue();
    val.trim();
    if (val.length() > 0 && !bleHasCmd) {
      bleCmdPending = val;
      bleHasCmd = true;
    }
  }
};

void handleCommand(String cmd) {
  cmd.trim();
  cmd.toUpperCase();
  if (cmd.length() == 0) return;

  if (cmd == "FWD") {
    autoMode = false;
    setMotors(HIGH, LOW, HIGH, LOW);
    sendReply("OK: FWD");
  } else if (cmd == "REV") {
    autoMode = false;
    setMotors(LOW, HIGH, LOW, HIGH);
    sendReply("OK: REV");
  } else if (cmd == "LEFT") {
    autoMode = false;
    setMotors(LOW, HIGH, HIGH, LOW);
    sendReply("OK: LEFT");
  } else if (cmd == "RIGHT") {
    autoMode = false;
    setMotors(HIGH, LOW, LOW, HIGH);
    sendReply("OK: RIGHT");
  } else if (cmd == "STOP") {
    autoMode = false;
    setMotors(LOW, LOW, LOW, LOW);
    sendReply("OK: STOP");
  } else if (cmd == "AUTO") {
    autoMode = true;
    sendReply("OK: AUTO (front ultrasonic guard active)");
  } else if (cmd == "DIST") {
    sendReply(formatAllDistances());
  } else {
    sendReply("Cmds: FWD | REV | LEFT | RIGHT | STOP | AUTO | DIST");
  }
}

unsigned long lastBlinkMs = 0;
unsigned long lastPrintMs = 0;
bool ledOn = false;

void setup() {
  Serial.begin(115200);
  delay(500); // Allow external 5V supply to stabilize before BLE RF startup

  pinMode(ENA_PIN, OUTPUT);
  pinMode(IN1_PIN, OUTPUT);
  pinMode(IN2_PIN, OUTPUT);
  pinMode(IN3_PIN, OUTPUT);
  pinMode(IN4_PIN, OUTPUT);
  pinMode(ENB_PIN, OUTPUT);

  for (int i = 0; i < 4; ++i) {
    pinMode(US_SENSORS[i].trigPin, OUTPUT);
    pinMode(US_SENSORS[i].echoPin, INPUT);
    digitalWrite(US_SENSORS[i].trigPin, LOW);
  }

  digitalWrite(ENA_PIN, HIGH);
  digitalWrite(ENB_PIN, HIGH);
  setMotors(LOW, LOW, LOW, LOW);

  BLEDevice::init("AURAMAN-ESP32S3");
  BLEServer* server = BLEDevice::createServer();
  server->setCallbacks(new ServerCB());

  BLEService* service = server->createService(SERVICE_UUID);
  pTxChar = service->createCharacteristic(
    TX_UUID, BLECharacteristic::PROPERTY_NOTIFY | BLECharacteristic::PROPERTY_READ
  );
  pTxChar->addDescriptor(new BLE2902());
  pTxChar->setValue("READY\n");

  BLECharacteristic* pRxChar = service->createCharacteristic(
    RX_UUID, BLECharacteristic::PROPERTY_WRITE | BLECharacteristic::PROPERTY_WRITE_NR
  );
  pRxChar->setCallbacks(new RxCB());

  service->start();
  BLEAdvertising* adv = BLEDevice::getAdvertising();
  adv->addServiceUUID(SERVICE_UUID);
  adv->setScanResponse(true);
  BLEDevice::startAdvertising();

  Serial.println("[BLE] Ready & advertising as AURAMAN-ESP32S3");
}

void loop() {
  if (Serial.available()) {
    handleCommand(Serial.readStringUntil('\n'));
  }
  if (bleHasCmd) {
    String cmd = bleCmdPending;
    bleCmdPending = "";
    bleHasCmd = false;
    handleCommand(cmd);
  }

  if (autoMode) {
    float frontCm = readSingleDistanceCm(0);
    if (frontCm > 0 && frontCm < STOP_DISTANCE_CM) {
      setMotors(LOW, LOW, LOW, LOW);
      sendReply("AUTO: F=" + String(frontCm, 1) + " cm -> STOP");
    } else {
      setMotors(HIGH, LOW, HIGH, LOW);
      sendReply(frontCm < 0 ? "AUTO: Clear -> FWD" : ("AUTO: F=" + String(frontCm, 1) + " cm -> FWD"));
    }
    delay(150);
  } else if (millis() - lastPrintMs >= 500) {
    lastPrintMs = millis();
    Serial.println(formatAllDistances());
  }

  // Heartbeat on ESP32-S3 RGB LED (GPIO 48): green blink = advertising, blue = BLE connected
  if (millis() - lastBlinkMs >= 500) {
    lastBlinkMs = millis();
    ledOn = !ledOn;
    if (bleConnected) {
      rgbLedWrite(48, 0, 0, ledOn ? 20 : 4);
    } else {
      rgbLedWrite(48, 0, ledOn ? 20 : 0, 0);
    }
  }
}
