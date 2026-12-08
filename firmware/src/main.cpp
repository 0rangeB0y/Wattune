// Wattune A0: coordinated USB diagnostics and encrypted BLE recording.
#include <Arduino.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLE2902.h>
#include <BLESecurity.h>
#include <Preferences.h>
#include "wire.h"

#include "gateway.h"
#if WATTUNE_BENCH
#include "bench_ecu.h"
#include "gateway_tests.h"
#else
#include <driver/twai.h>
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

#if WATTUNE_BENCH
constexpr uint8_t sourceFlag=1;
BenchECU bench;
#else
constexpr uint8_t sourceFlag=0;
bool canReady=false;
#endif
bool hostFrame(void*, const Frame& f) {
    Serial.printf("%lu - 7e8 S 0 8", (unsigned long)micros());
    for(auto b:f.b)Serial.printf(" %x", b);
    Serial.print("\r\n"); return true;
}
bool ecuFrame(void*, const Frame& f) {
#if WATTUNE_BENCH
    bench.input(f,millis()); return true;
#else
    if(!canReady)return false;
    twai_status_info_t status;
    if(twai_get_status_info(&status)!=ESP_OK || status.state!=TWAI_STATE_RUNNING)return false;
    twai_message_t message{}; message.identifier=0x7e0; message.data_length_code=8;
    message.ss=1; // no unbounded hardware retransmission if ECU is absent
    memcpy(message.data,f.b,8);
    return twai_transmit(&message,0)==ESP_OK;
#endif
}
void vehicleSample(void*, uint8_t pid,uint16_t value,uint32_t now) {
    if(!active)return;
    samples.push(packet(1,sourceFlag,stream,++sequence,now-epoch,pid,value));
}
Gateway gateway(hostFrame,ecuFrame,vehicleSample,nullptr);
char serialLine[32]{}; size_t serialAt=0; bool serialOverflow=false;
void serviceVehicle(uint32_t now) {
    // Bound serial work per loop so BLE commands and CAN receive never starve.
    for(unsigned i=0;i<256 && Serial.available();i++) {
        char c=Serial.read();
        if(c=='\r') {
            if(!serialOverflow && serialAt==8 && memcmp(serialLine,"WATTUNE?",8)==0) {
                Serial.printf("WATTUNE mode=%s completed=%lu timeouts=%lu rejected=%lu dropped=%lu active=%u\n",
                    WATTUNE_BENCH?"bench":"live",(unsigned long)gateway.completed,
                    (unsigned long)gateway.timeouts,(unsigned long)gateway.rejected,
                    (unsigned long)samples.dropped,active);
            }
            Frame f;
            if(!serialOverflow && parseUSB(serialLine,serialAt,f))gateway.usb(f,now);
            serialAt=0; serialOverflow=false;
        } else if(c!='\n') {
            if(serialAt<sizeof(serialLine))serialLine[serialAt++]=c;
            else serialOverflow=true;
        }
    }
    gateway.phoneActive=active;
#if WATTUNE_BENCH
    bench.poll(now); Frame frame;
    for(unsigned i=0;i<32 && bench.pop(frame);i++)gateway.can(frame,now);
#else
    twai_message_t message;
    for(unsigned i=0;canReady && i<64 && twai_receive(&message,0)==ESP_OK;i++) {
        if(message.extd || message.rtr || message.identifier!=0x7e8 || message.data_length_code!=8)continue;
        Frame f; memcpy(f.b,message.data,8); gateway.can(f,now);
    }
#endif
    gateway.poll(now,active);
}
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
    Serial.begin(1000000);
#if WATTUNE_BENCH
    delay(300);
    unsigned checks=0; int failed=runGatewayTests(checks);
    Serial.printf("WATTUNE BENCH SELFTEST %s checks=%u line=%d\n",failed?"FAIL":"PASS",checks,failed);
    if(failed)while(true)delay(1000);
    Serial.println("Wattune USB + BLE BENCH: CAN DISABLED; simulated ECU.");
#else
    // A0 transceiver enable pins and RX/TX confirmed from ESP32RET A0 setup.
    pinMode(13,OUTPUT);digitalWrite(13,LOW);
    pinMode(21,OUTPUT);digitalWrite(21,LOW);
    twai_general_config_t general=TWAI_GENERAL_CONFIG_DEFAULT(GPIO_NUM_5,GPIO_NUM_4,TWAI_MODE_NORMAL);
    general.tx_queue_len=4;general.rx_queue_len=64;
    twai_timing_config_t timing=TWAI_TIMING_CONFIG_500KBITS();
    twai_filter_config_t filter{}; filter.single_filter=true;
    filter.acceptance_code=0x7e8u<<21; filter.acceptance_mask=~(0x7ffu<<21);
    canReady=twai_driver_install(&general,&timing,&filter)==ESP_OK && twai_start()==ESP_OK;
    Serial.printf("Wattune USB + BLE LIVE: CAN %s; idle until a read request or phone recording.\n",canReady?"ready":"unavailable");
#endif
    Preferences preferences; preferences.begin("wattune-ble", false);
    passkey=preferences.getUInt("pin", 0);
    if (passkey<100000 || passkey>999999) {
        passkey=100000+esp_random()%900000; preferences.putUInt("pin", passkey);
    }
    preferences.end();
    Serial.printf("Pairing code (keep private): %06u\n", passkey);
    stream=newStream(); epoch=millis();
    commands=xQueueCreate(16, sizeof(Command));
    BLEDevice::init(WATTUNE_BENCH ? "Wattune A0 BENCH" : "Wattune A0");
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
    serviceVehicle(now);
    if (connected && authenticated) {
        if (statusPending || uint32_t(now-lastStatus)>1000) {
            notifyPacket(packet(2, sourceFlag|(active?2:0), stream, sequence, uint32_t(now-epoch)>86400000?86400000:now-epoch));
            statusPending=false; lastStatus=now;
        }
        const Packet* p=samples.front();
        if (p && (get32(p->bytes+8)!=sentSequence || uint32_t(now-lastSend)>=500)) {
            notifyPacket(*p); sentSequence=get32(p->bytes+8); lastSend=now;
        }
    }
    delay(2);
}
