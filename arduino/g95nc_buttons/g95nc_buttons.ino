// G95NC buttons: Work / Personal / Mixed from an Arduino wired to the monitor's spare HDMI 3 port.
// The Arduino talks DDC/CI over HDMI pins 15 (SCL) and 16 (SDA), the same commands g95nc.sh sends
// from the Mac. Wiring: ../WIRING.html (Uno/Nano: SDA A4, SCL A5, HPD D2; Pro Micro/Leonardo: SDA D2,
// SCL D3, HPD D7). Serial Monitor at 115200 for testing:
//   i = I2C scan (expect 0x37 DDC/CI and 0x50 EDID)   l = line levels   s = status   w/p/m = Work/Personal/Mixed
//
// Codes (firmware 1009.2, see HANDOFF.md):
//   0x60 input: write 0x0F DisplayPort; reads 0x0F DP, 0x11 HDMI 1, 0x12 HDMI 2 (in PBP: the left pane)
//   0xE2 layout: write 0x00 off, 0x01 last-used layout; reads 0x3900/0x390E single, 0x3901 PBP, 0x390F PIP
//   0xE3 panes: write (pane << 8) | source; reads (left source << 8) | right source
//   sources: 0x00 HDMI 1, 0x01 HDMI 2, 0x02 HDMI 3, 0x10 DP

#include <Wire.h>

const uint8_t DDC_ADDR = 0x37;    // DDC/CI (0x6E/0x6F on the wire)
const uint8_t EDID_ADDR = 0x50;

// Hot plug detect: high when the monitor sees this port. On the 32U4 (Pro Micro, Leonardo) D2/D3 are
// SDA/SCL, so HPD moves to D7 there.
#if defined(__AVR_ATmega32U4__)
const uint8_t PIN_HPD = 7;
#else
const uint8_t PIN_HPD = 2;
#endif
const uint8_t PIN_WORK = 4;
const uint8_t PIN_PERSONAL = 5;
const uint8_t PIN_MIXED = 6;
const uint8_t PIN_LED = 9;

const uint16_t WORK_LEFT = 0x0000, WORK_RIGHT = 0x0101;    // HDMI 1 | HDMI 2
const uint16_t MIXED_LEFT = 0x0010, MIXED_RIGHT = 0x0100;  // DP | HDMI 1
const uint16_t PERSONAL_INPUT = 0x0F;                       // DisplayPort

const unsigned long LAYOUT_WAIT = 15000;  // the monitor re-syncs for ~10-15 s after a layout change
const unsigned long SETTLE = 4000;        // after a pane write

// ---- DDC/CI ----

bool vcpSet(uint8_t code, uint16_t value) {
  uint8_t msg[] = {0x51, 0x84, 0x03, code, uint8_t(value >> 8), uint8_t(value)};
  uint8_t chk = 0x6E;
  for (uint8_t b : msg) chk ^= b;
  Wire.beginTransmission(DDC_ADDR);
  Wire.write(msg, sizeof msg);
  Wire.write(chk);
  bool ok = Wire.endTransmission() == 0;
  Serial.print(F("set 0x")); Serial.print(code, HEX); Serial.print(F(" = 0x")); Serial.print(value, HEX);
  Serial.println(ok ? F("") : F(" (no ACK)"));
  delay(50);
  return ok;
}

bool vcpGetOnce(uint8_t code, uint16_t &value) {
  uint8_t msg[] = {0x51, 0x82, 0x01, code};
  uint8_t chk = 0x6E;
  for (uint8_t b : msg) chk ^= b;
  Wire.beginTransmission(DDC_ADDR);
  Wire.write(msg, sizeof msg);
  Wire.write(chk);
  if (Wire.endTransmission() != 0) return false;
  delay(40);
  // Reply: 6E 88 02 result code type maxH maxL curH curL checksum
  uint8_t r[11];
  if (Wire.requestFrom(DDC_ADDR, (uint8_t)sizeof r) != sizeof r) return false;
  for (uint8_t &b : r) b = Wire.read();
  uint8_t c = 0x50;  // replies are checksummed against the host's virtual address 0x50
  for (uint8_t i = 0; i < 10; i++) c ^= r[i];
  delay(50);
  if (r[1] != 0x88 || r[2] != 0x02 || r[3] != 0x00 || r[4] != code || r[10] != c) return false;
  value = (uint16_t(r[8]) << 8) | r[9];
  return true;
}

bool validSource(uint8_t s) { return s == 0x00 || s == 0x01 || s == 0x02 || s == 0x10; }

bool validReply(uint8_t code, uint16_t v) {
  switch (code) {
    case 0x60: return v == 0x0F || v == 0x11 || v == 0x12 || v == 0x05 || v == 0x06;
    case 0xE2: return (v >> 8) == 0x39;
    case 0xE3: return validSource(v >> 8) && validSource(v & 0xFF);
  }
  return true;
}

// Three tries, rejecting replies outside the code's range (the monitor answers late while re-syncing).
bool vcpGet(uint8_t code, uint16_t &value) {
  for (uint8_t i = 0; i < 3; i++) {
    if (vcpGetOnce(code, value) && validReply(code, value)) return true;
    delay(1000);
  }
  Serial.print(F("read 0x")); Serial.print(code, HEX); Serial.println(F(" failed"));
  return false;
}

// 2-way or 3-way PBP. Single, PIP and 0x390E are not.
bool isSplit(uint16_t layout) { return (layout & 0xFF) >= 1 && (layout & 0xFF) <= 9; }

// ---- modes (same steps as g95nc.sh) ----

bool splitPanes(uint16_t left, uint16_t right) {
  uint16_t want = ((left & 0xFF) << 8) | (right & 0xFF);
  uint16_t layout, panes;
  if (!vcpGet(0xE2, layout)) return false;
  if (!isSplit(layout)) {
    vcpSet(0xE2, 0x01);
    delay(LAYOUT_WAIT);
    if (!vcpGet(0xE2, layout)) return false;
    if (layout == 0x390F) {
      // Remembered PIP: no DDC path from there to PBP. Back out; turn on PBP once with the joystick.
      Serial.println(F("monitor remembered PIP: turn on PBP once with the joystick"));
      vcpSet(0xE2, 0x00);
      delay(LAYOUT_WAIT);
      return false;
    }
    if (!isSplit(layout)) return false;
  }
  for (uint8_t attempt = 0; attempt < 2; attempt++) {
    bool havePanes = vcpGet(0xE3, panes);
    if (havePanes && panes == want) return true;
    // Moving a source to the other pane while it's still showing there may be refused, so when the
    // new left source is what the right pane shows now, set the right pane first.
    if (havePanes && (panes & 0xFF) == (left & 0xFF)) {
      vcpSet(0xE3, right); delay(SETTLE);
      vcpSet(0xE3, left); delay(SETTLE);
    } else {
      if (!havePanes || (panes >> 8) != (left & 0xFF)) { vcpSet(0xE3, left); delay(SETTLE); }
      if (!havePanes || (panes & 0xFF) != (right & 0xFF)) { vcpSet(0xE3, right); delay(SETTLE); }
    }
  }
  return vcpGet(0xE3, panes) && panes == want;
}

bool personal() {
  uint16_t layout, input;
  // In PBP 0x60 reads the left pane, so from Mixed (DP left) an unknown layout would pass the check below.
  if (!vcpGet(0xE2, layout)) return false;
  if (isSplit(layout) || layout == 0x390F) {
    vcpSet(0xE2, 0x00);
    delay(LAYOUT_WAIT);
  }
  for (uint8_t attempt = 0; attempt < 2; attempt++) {
    if (vcpGet(0x60, input) && input == PERSONAL_INPUT) return true;
    vcpSet(0x60, PERSONAL_INPUT);
    for (uint8_t i = 0; i < 8; i++) {
      delay(1500);
      if (vcpGetOnce(0x60, input) && input == PERSONAL_INPUT) return true;
    }
  }
  return false;
}

void status() {
  uint16_t v;
  Serial.print(F("HPD: ")); Serial.println(digitalRead(PIN_HPD) ? F("high (monitor sees the port)") : F("LOW"));
  if (vcpGet(0x60, v)) { Serial.print(F("0x60 input: 0x")); Serial.println(v, HEX); }
  if (vcpGet(0xE2, v)) { Serial.print(F("0xE2 layout: 0x")); Serial.println(v, HEX); }
  if (vcpGet(0xE3, v)) { Serial.print(F("0xE3 panes: 0x")); Serial.println(v, HEX); }
}

void scan() {
  for (uint8_t a = 1; a < 0x78; a++) {
    Wire.beginTransmission(a);
    if (Wire.endTransmission() == 0) {
      Serial.print(F("found 0x")); Serial.print(a, HEX);
      Serial.println(a == DDC_ADDR ? F(" DDC/CI") : a == EDID_ADDR ? F(" EDID") : F(""));
    }
  }
  Serial.println(F("scan done"));
}

// Idle levels with the Arduino's own pull-ups off: SDA and SCL should read high from R1/R2.
void lines() {
  Wire.end();
  pinMode(SDA, INPUT); pinMode(SCL, INPUT);
  delay(5);
  Serial.print(F("SDA ")); Serial.print(digitalRead(SDA) ? F("high") : F("LOW"));
  Serial.print(F(", SCL ")); Serial.print(digitalRead(SCL) ? F("high") : F("LOW"));
  Serial.print(F(", HPD ")); Serial.println(digitalRead(PIN_HPD) ? F("high") : F("LOW"));
  Wire.begin();
  Wire.setClock(50000);
  Wire.setWireTimeout(25000, true);
}

// Bit-banged probe on any two pins (released = INPUT, low = OUTPUT), to spot SDA/SCL wired the wrong way round.
void swLine(uint8_t pin, bool high) { pinMode(pin, high ? INPUT : OUTPUT); delayMicroseconds(10); }

bool swProbe(uint8_t sda, uint8_t scl, uint8_t addr) {
  digitalWrite(sda, LOW); digitalWrite(scl, LOW);
  swLine(sda, true); swLine(scl, true);
  swLine(sda, false); swLine(scl, false);  // start
  uint8_t b = addr << 1;
  for (uint8_t i = 0; i < 8; i++, b <<= 1) {
    swLine(sda, b & 0x80); swLine(scl, true); swLine(scl, false);
  }
  swLine(sda, true); swLine(scl, true);
  bool ack = digitalRead(sda) == LOW;
  swLine(scl, false);
  swLine(sda, false); swLine(scl, true); swLine(sda, true);  // stop
  return ack;
}

void swapScan() {
  Wire.end();
  const uint8_t ways[2][2] = {{SDA, SCL}, {SCL, SDA}};
  for (uint8_t w = 0; w < 2; w++) {
    Serial.print(w == 0 ? F("as wired:") : F("swapped: "));
    for (uint8_t a = 1; a < 0x78; a++) {
      if (swProbe(ways[w][0], ways[w][1], a)) { Serial.print(F(" 0x")); Serial.print(a, HEX); }
    }
    Serial.println();
  }
  Wire.begin();
  Wire.setClock(50000);
  Wire.setWireTimeout(25000, true);
}

// ---- buttons and LED ----

void blink(uint8_t times, unsigned int ms) {
  for (uint8_t i = 0; i < times; i++) {
    digitalWrite(PIN_LED, HIGH); delay(ms);
    digitalWrite(PIN_LED, LOW); delay(ms);
  }
}

// LED stays on while a switch runs (15-20 s), then one long blink = done, fast blinks = failed.
void run(char mode) {
  digitalWrite(PIN_LED, HIGH);
  bool ok = false;
  switch (mode) {
    case 'w': Serial.println(F("-> WORK")); ok = splitPanes(WORK_LEFT, WORK_RIGHT); break;
    case 'm': Serial.println(F("-> MIXED")); ok = splitPanes(MIXED_LEFT, MIXED_RIGHT); break;
    case 'p': Serial.println(F("-> PERSONAL")); ok = personal(); break;
  }
  digitalWrite(PIN_LED, LOW);
  Serial.println(ok ? F("done") : F("FAILED"));
  if (ok) blink(1, 800); else blink(10, 100);
}

bool pressed(uint8_t pin) {
  if (digitalRead(pin) == HIGH) return false;
  delay(30);
  if (digitalRead(pin) == HIGH) return false;
  while (digitalRead(pin) == LOW) {}
  return true;
}

void setup() {
  pinMode(PIN_HPD, INPUT);
  pinMode(PIN_WORK, INPUT_PULLUP);
  pinMode(PIN_PERSONAL, INPUT_PULLUP);
  pinMode(PIN_MIXED, INPUT_PULLUP);
  pinMode(PIN_LED, OUTPUT);
  Serial.begin(115200);
  while (!Serial && millis() < 3000) {}  // 32U4 USB serial: give the Serial Monitor a moment to attach
  Wire.begin();
  Wire.setClock(50000);  // DDC allows 100 kHz; half that leaves margin for a long HDMI cable
  Wire.setWireTimeout(25000, true);  // reset instead of hanging if the monitor holds the bus mid-re-sync
  delay(500);
  Serial.println(F("G95NC buttons. i = scan, l = lines, s = status, w/p/m = Work/Personal/Mixed"));
  if (digitalRead(PIN_HPD) == LOW) {
    Serial.println(F("HPD is low: the monitor doesn't see this port (check pin 18 +5V and pin 17 GND)"));
    blink(3, 300);
  }
}

void loop() {
  if (pressed(PIN_WORK)) run('w');
  if (pressed(PIN_PERSONAL)) run('p');
  if (pressed(PIN_MIXED)) run('m');
  if (Serial.available()) {
    char c = Serial.read();
    if (c == 'i') scan();
    else if (c == 's') status();
    else if (c == 'l') lines();
    else if (c == 'x') swapScan();
    else if (c == 'w' || c == 'p' || c == 'm') run(c);
  }
}
