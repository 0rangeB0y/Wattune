// BLE transport proof only. This image contains no CAN driver or vehicle requests.
#include <Arduino.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLE2902.h>
#include <BLESecurity.h>
#include <Preferences.h>
#include "wire.h"

#if !WATTUNE_DEMO_ONLY
#error "Only the CAN-disabled demo image is implemented and reviewed."
#endif

using namespace Wattune;
const char* serviceUUID="7bc01000-96ce-4cce-a5a0-8d567b11e001";
const char* dataUUID="7bc01001-96ce-4cce-a5a0-8d567b11e001";
const char* controlUUID="7bc01002-96ce-4cce-a5a0-8d567b11e001";
BLECharacteristic* dataCharacteristic;
Ring<512> samples;
struct Command { uint8_t bytes[10]; };
QueueHandle_t commands;
volatile bool connected=false, authenticated=false, needsAdvertising=false;
uint32_t passkey, stream, sequence=0, epoch=0, lastSample=0, lastSend=0;
uint32_t lastStatus=0, lastContact=0, sentSequence=0;
bool active=false, statusPending=false;

uint32_t newStream() { uint32_t id; do { id=esp_random(); } while(!id); return id; }
class ServerCallbacks : public BLEServerCallbacks {
    void onConnect(BLEServer*) override { connected=true; authenticated=false; }
    void onDisconnect(BLEServer*) override {
        connected=false; authenticated=false; needsAdvertising=true;
    }
};
class SecurityCallbacks : public BLESecurityCallbacks {
    uint32_t onPassKeyRequest() override { return passkey; }
    void onPassKeyNotify(uint32_t pin) override { Serial.printf("Pairing code: %06u\n", pin); }
    bool onConfirmPIN(uint32_t) override { return false; } // display-only passkey entry
    bool onSecurityRequest() override { return true; }
    void onAuthenticationComplete(esp_ble_auth_cmpl_t result) override {
        authenticated=result.success;
    }
};
class ControlCallbacks : public BLECharacteristicCallbacks {
    void onWrite(BLECharacteristic* characteristic) override {
        auto value=characteristic->getValue();
        if (!authenticated || value.size()!=10 || uint8_t(value[0])!=1) return;
        Command command; memcpy(command.bytes, value.data(), 10);
        xQueueSend(commands, &command, 0); // only loop() mutates stream/buffer state
    }
};
void notifyPacket(const Packet& p) {
    dataCharacteristic->setValue(const_cast<uint8_t*>(p.bytes), packetSize);
    dataCharacteristic->notify();
}
void setup() {
    Serial.begin(115200);
    Serial.println("Wattune BLE DEMO ONLY: CAN is not initialized.");
    Preferences preferences; preferences.begin("wattune-ble", false);
    passkey=preferences.getUInt("pin", 0);
    if (passkey<100000 || passkey>999999) {
        passkey=100000+esp_random()%900000; preferences.putUInt("pin", passkey);
    }
    preferences.end();
    Serial.printf("Pairing code (keep private): %06u\n", passkey);
    stream=newStream(); epoch=millis();
    commands=xQueueCreate(16, sizeof(Command));
    BLEDevice::init("Wattune A0 DEMO");
    BLEDevice::setEncryptionLevel(ESP_BLE_SEC_ENCRYPT_MITM);
    BLEDevice::setSecurityCallbacks(new SecurityCallbacks());
    auto* security=new BLESecurity();
    // This library's setStaticPIN resets authentication mode. Set it first.
    security->setStaticPIN(passkey);
    security->setAuthenticationMode(ESP_LE_AUTH_REQ_SC_MITM_BOND);
    security->setCapability(ESP_IO_CAP_OUT);
    security->setInitEncryptionKey(ESP_BLE_ENC_KEY_MASK | ESP_BLE_ID_KEY_MASK);
    security->setRespEncryptionKey(ESP_BLE_ENC_KEY_MASK | ESP_BLE_ID_KEY_MASK);
    auto* server=BLEDevice::createServer(); server->setCallbacks(new ServerCallbacks());
    auto* service=server->createService(serviceUUID);
    dataCharacteristic=service->createCharacteristic(dataUUID, BLECharacteristic::PROPERTY_NOTIFY);
    auto* descriptor=new BLE2902();
    descriptor->setAccessPermissions(ESP_GATT_PERM_READ_ENCRYPTED | ESP_GATT_PERM_WRITE_ENCRYPTED);
    dataCharacteristic->addDescriptor(descriptor);
    auto* control=service->createCharacteristic(controlUUID, BLECharacteristic::PROPERTY_WRITE);
    control->setAccessPermissions(ESP_GATT_PERM_WRITE_ENC_MITM);
    control->setCallbacks(new ControlCallbacks());
    service->start();
    auto* advertising=BLEDevice::getAdvertising();
    advertising->addServiceUUID(serviceUUID); advertising->setScanResponse(true);
    advertising->start();
}
void loop() {
    uint32_t now=millis();
    if (needsAdvertising) { needsAdvertising=false; BLEDevice::startAdvertising(); }
    Command command;
    while (xQueueReceive(commands, &command, 0)==pdTRUE) {
        const uint8_t op=command.bytes[1];
        const uint32_t requested=get32(command.bytes+2), ack=get32(command.bytes+6);
        if (op==1 && requested!=0 && ack==0) {
            if (!active && !samples.front()) {
                stream=requested; sequence=0; epoch=now; samples.clear();
                active=true; lastSample=now; sentSequence=0;
            }
            statusPending=true; lastContact=now;
        } else if (op==3) {
            statusPending=true; sentSequence=0; lastContact=now;
        } else if (requested==stream && op==2) {
            active=false; statusPending=true; lastContact=now;
        } else if (requested==stream && op==5 && ack==0) {
            // Only after the user explicitly saves this stream as interrupted.
            active=false; samples.clear(); sentSequence=0;
            statusPending=true; lastContact=now;
        } else if (requested==stream && op==4) {
            if (samples.ack(stream, ack)) { sentSequence=0; }
            lastContact=now;
        }
    }
    // Bound disconnected collection; no persistent storage is promised.
    if (active && (uint32_t(now-lastContact)>60000 || uint32_t(now-epoch)>=86400000)) {
        active=false; statusPending=true;
    }
    if (active && uint32_t(now-lastSample)>=100) {
        lastSample=now; ++sequence;
        const uint8_t pid=(sequence%2) ? 0x0C : 0x0D;
        const uint16_t value=pid==0x0C ? uint16_t((800+(sequence%100)*20)*4) : uint16_t(sequence%90);
        samples.push(packet(1, 1, stream, sequence, now-epoch, pid, value));
    }
    if (connected && authenticated) {
        if (statusPending || uint32_t(now-lastStatus)>1000) {
            notifyPacket(packet(2, 1|(active?2:0), stream, sequence, now-epoch));
            statusPending=false; lastStatus=now;
        }
        const Packet* p=samples.front();
        if (p && (get32(p->bytes+8)!=sentSequence || uint32_t(now-lastSend)>=500)) {
            notifyPacket(*p); sentSequence=get32(p->bytes+8); lastSend=now;
        }
    }
    delay(2);
}
