// Wattune A0: coordinated USB diagnostics and encrypted BLE recording.
#include <Arduino.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLE2902.h>
#include <BLESecurity.h>
#include <Preferences.h>
#include <esp32-hal-rgb-led.h>
#include "wire.h"
#include "compact.h"
#include "ordered.h"

#include "gateway.h"
#include "collector.h"
#if WATTUNE_BENCH
#include "bench_ecu.h"
#include "gateway_tests.h"
#include "collector_tests.h"
#include "compact_tests.h"
#include "ordered_tests.h"
#else
#include <driver/twai.h>
#endif

using namespace Wattune;
const char* serviceUUID="7bc01000-96ce-4cce-a5a0-8d567b11e001";
const char* dataUUID="7bc01001-96ce-4cce-a5a0-8d567b11e001";
const char* controlUUID="7bc01002-96ce-4cce-a5a0-8d567b11e001";
BLECharacteristic* dataCharacteristic;
BLE2902* dataSubscription;
Ring<2048> samples;
struct Command { uint8_t bytes[10];uint32_t connection; };
QueueHandle_t commands;
volatile uint32_t connectionGeneration=0;
volatile bool connected=false, authenticated=false, needsAdvertising=false;
volatile uint32_t authEvents=0, controlWrites=0, rejectedControls=0, queuedControls=0;
volatile uint8_t authFailure=0;
uint32_t notifications=0;
uint32_t notifyAccepted=0, notifyFailed=0;
bool lastNotifyAccepted=false;
volatile uint16_t connectionInterval=0, connectionLatency=0;
volatile uint8_t connectionUpdateStatus=255;
volatile uint16_t peerMTU=23;
volatile uint8_t compactMode=0;
uint32_t packedFrames=0, sentMeasurements=0, payloadBytes=0, notifyRetryAt=0;
bool notifyBackoff=false;
uint32_t passkey, stream, sequence=0, epoch=0, lastSample=0, lastSend=0;
uint32_t lastStatus=0, lastContact=0, sentSequence=0;
bool active=false, statusPending=false, streamSimulation=false;
uint32_t highestSent=0, lastProgress=0;
uint16_t simulationRate=200;
bool phoneStorageWarning=false;
uint32_t phoneStorageAt=0;

void updateStatusLED(uint32_t now) {
    // Update only on color transitions; blinking never delays CAN/BLE service.
    // Bonding is persistent. The indicator describes the current secure link,
    // not whether a pairing key is stored or whether the ECU has been verified.
    const bool yellow=active && phoneStorageWarning && uint32_t(now-phoneStorageAt)<15000;
    const uint8_t color=connected && authenticated?(yellow?3:2):(now%2000<700?1:0);
    static uint8_t previous=255;
    if(color==previous)return;
    previous=color;
    neopixelWrite(2,color==3?12:0,(color==2 || color==3)?12:0,color==1?12:0);
}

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
void legacySample(void*,uint8_t,uint16_t,uint32_t) {}
Gateway gateway(hostFrame,ecuFrame,legacySample,nullptr);
void measurementSample(void*,uint8_t channel,const uint8_t* raw,size_t width,uint32_t now) {
    if(!active || streamSimulation)return;
    samples.push(packetV2(channel,sourceFlag,stream,++sequence,now-epoch,raw,width));
}
Collector collector(gateway,measurementSample,nullptr);
void responseReceived(void*,const uint8_t* req,size_t rn,const uint8_t* data,size_t n,bool phone,uint32_t now) {
    collector.receive(req,rn,data,n,phone,now);
}
void simulatedSample(uint32_t now) {
    const auto& m=measurements[sequence%measurementCount];uint8_t raw[4]{};
    unsigned value=m.width==1?80:3200;
    if(m.service==6)value=0;
    if(m.service==0) {float f=250.f;memcpy(&value,&f,4);}
    for(size_t i=0;i<m.width;i++)raw[m.width-1-i]=value>>(i*8);
    samples.push(packetV2(m.id,1,stream,++sequence,now-epoch,raw,m.width));
}
char serialLine[32]{}; size_t serialAt=0; bool serialOverflow=false;
void serviceVehicle(uint32_t now) {
    // Bound serial work per loop so BLE commands and CAN receive never starve.
    for(unsigned i=0;i<256 && Serial.available();i++) {
        char c=Serial.read();
        if(c=='\r') {
            if(!serialOverflow && serialAt==8 && memcmp(serialLine,"WATTUNE?",8)==0) {
                Serial.printf("WATTUNE wire=2 mode=%s completed=%lu timeouts=%lu rejected=%lu dropped=%lu active=%u identity=%u queued=%u\n",
                    WATTUNE_BENCH?"bench":"live",(unsigned long)gateway.completed,
                    (unsigned long)gateway.timeouts,(unsigned long)gateway.rejected,
                    (unsigned long)samples.dropped,active,collector.identity,unsigned(samples.size()));
                Serial.printf("WATTUNE BLE connected=%u authenticated=%u subscribed=%u auth_events=%lu auth_failure=%u writes=%lu rejected=%lu queued=%lu notifications=%lu\n",
                    connected,authenticated,dataSubscription && dataSubscription->getNotifications(),(unsigned long)authEvents,authFailure,
                    (unsigned long)controlWrites,(unsigned long)rejectedControls,(unsigned long)queuedControls,(unsigned long)notifications);
                Serial.printf("WATTUNE TRANSFER window=%u interval_us=%lu latency=%u update_status=%u accepted=%lu failed=%lu\n",
                    unsigned(notificationWindow),(unsigned long)connectionInterval*1250,connectionLatency,connectionUpdateStatus,
                    (unsigned long)notifyAccepted,(unsigned long)notifyFailed);
                Serial.printf("WATTUNE PACKING mtu=%u enabled=%u frames=%lu measurements=%lu bytes=%lu\n",
                    peerMTU,compactMode,(unsigned long)packedFrames,(unsigned long)sentMeasurements,(unsigned long)payloadBytes);
            }
            Frame f;
            if(!serialOverflow && parseUSB(serialLine,serialAt,f))gateway.usb(f,now);
            serialAt=0; serialOverflow=false;
        } else if(c!='\n') {
            if(serialAt<sizeof(serialLine))serialLine[serialAt++]=c;
            else serialOverflow=true;
        }
    }
    gateway.phoneActive=false;
    collector.enabled=active && !streamSimulation;
    collector.backpressure=samples.size()>=1536;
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
    gateway.poll(now,false);
    collector.poll(now);
}
uint32_t newStream() { uint32_t id; do { id=esp_random(); } while(!id); return id; }
class ServerCallbacks : public BLEServerCallbacks {
    void onConnect(BLEServer*) override { ++connectionGeneration;connected=true; authenticated=false;compactMode=0;peerMTU=23; }
    void onMtuChanged(BLEServer*,esp_ble_gatts_cb_param_t* param) override { peerMTU=param->mtu.mtu; }
    void onConnect(BLEServer* server, esp_ble_gatts_cb_param_t* param) override {
        connectionInterval=param->connect.conn_params.interval;
        connectionLatency=param->connect.conn_params.latency;
        connectionUpdateStatus=255;
        // 15–30 ms, no skipped events, 4 s supervision timeout. The phone makes
        // the final choice; record its actual parameters rather than assuming.
        server->updateConnParams(param->connect.remote_bda,12,24,0,400);
    }
    void onDisconnect(BLEServer*) override {
        connected=false;++connectionGeneration; authenticated=false;compactMode=0; needsAdvertising=true;
    }
};
void gapDiagnostics(esp_gap_ble_cb_event_t event, esp_ble_gap_cb_param_t* param) {
    if(event==ESP_GAP_BLE_UPDATE_CONN_PARAMS_EVT) {
        connectionUpdateStatus=param->update_conn_params.status;
        if(param->update_conn_params.status==ESP_BT_STATUS_SUCCESS) {
            connectionInterval=param->update_conn_params.conn_int;
            connectionLatency=param->update_conn_params.latency;
        }
    }
}
class SecurityCallbacks : public BLESecurityCallbacks {
    uint32_t onPassKeyRequest() override { return passkey; }
    void onPassKeyNotify(uint32_t pin) override { Serial.printf("Pairing code: %06u\n", pin); }
    bool onConfirmPIN(uint32_t) override { return false; } // display-only passkey entry
    bool onSecurityRequest() override { return true; }
    void onAuthenticationComplete(esp_ble_auth_cmpl_t result) override {
        ++authEvents; authFailure=result.success?0:result.fail_reason;
        authenticated=result.success;
    }
};
class ControlCallbacks : public BLECharacteristicCallbacks {
    void onWrite(BLECharacteristic* characteristic) override {
        auto value=characteristic->getValue();
        ++controlWrites;
        if (!connected || value.size()!=10 || uint8_t(value[0])!=2) { ++rejectedControls; return; }
        // Bluedroid delivers this callback only after the control characteristic's
        // ESP_GATT_PERM_WRITE_ENC_MITM check. A successful secured write is proof
        // of this link's encryption, even if the GAP authentication callback raced
        // with onConnect and the application flag was reset. Do not weaken GATT
        // permissions or infer security from connection/subscription alone.
        authenticated=true;
        Command command;command.connection=connectionGeneration; memcpy(command.bytes, value.data(), 10);
        if(xQueueSend(commands, &command, 0)==pdTRUE)++queuedControls;
        else ++rejectedControls; // only loop() mutates stream/buffer state
    }
};
class DataCallbacks : public BLECharacteristicCallbacks {
    void onStatus(BLECharacteristic*, Status status, uint32_t) override {
        // Arduino-ESP32 2.0.17 invokes this synchronously from notify().
        // Stack acceptance is not phone persistence; only the phone ACK frees data.
        lastNotifyAccepted=status==Status::SUCCESS_NOTIFY;
    }
};
bool notifyBytes(const uint8_t* bytes,size_t length) {
    if(!connected || !authenticated || !dataSubscription->getNotifications())return false;
    if(length>size_t(peerMTU-3))return false;
    lastNotifyAccepted=false;
    dataCharacteristic->setValue(const_cast<uint8_t*>(bytes),length);
    dataCharacteristic->notify();
    ++notifications;
    if(lastNotifyAccepted) { ++notifyAccepted;payloadBytes+=length; }
    else { ++notifyFailed;notifyRetryAt=millis();notifyBackoff=true; }
    return lastNotifyAccepted;
}
bool notifyPacket(const Packet& p) { return notifyBytes(p.bytes,packetSize); }
void setup() {
    Serial.begin(1000000);
    updateStatusLED(0); // Start blue while waiting for the phone's secure link.
#if WATTUNE_BENCH
    delay(300);
    unsigned checks=0; int failed=runGatewayTests(checks);
    if(!failed)failed=runCollectorTests(checks);
    if(!failed)failed=runCompactTests(checks);
    if(!failed)failed=runOrderedTests(checks);
    Serial.printf("WATTUNE BENCH SELFTEST %s checks=%u line=%d\n",failed?"FAIL":"PASS",checks,failed);
    if(failed)while(true)delay(1000);
    benchmarkOrderedCodec();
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
    gateway.response=responseReceived;
    commands=xQueueCreate(16, sizeof(Command));
    BLEDevice::init(WATTUNE_BENCH ? "Wattune A0 BENCH" : "Wattune A0");
    BLEDevice::setMTU(185);
    BLEDevice::setCustomGapHandler(gapDiagnostics);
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
    dataCharacteristic->setCallbacks(new DataCallbacks());
    auto* descriptor=new BLE2902();
    dataSubscription=descriptor;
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
    updateStatusLED(now);
    if (needsAdvertising) { needsAdvertising=false; BLEDevice::startAdvertising(); }
    Command command;
    while (xQueueReceive(commands, &command, 0)==pdTRUE) {
        if(!connected || command.connection!=connectionGeneration)continue;
        const uint8_t op=command.bytes[1];
        const uint32_t requested=get32(command.bytes+2), ack=get32(command.bytes+6);
        if ((op==1 && ack==0 || op==6 && (ack==200 || ack==400)) && requested!=0) {
            if (!active && !samples.front()) {
                stream=requested; sequence=0; epoch=now; samples.clear(); phoneStorageWarning=false;
                active=true; lastSample=now; sentSequence=highestSent=0; lastProgress=now;
                streamSimulation=op==6; simulationRate=op==6?ack:200; collector.reset();
            }
            statusPending=true; lastContact=now;
        } else if (op==7 && requested==0 && (ack==1 || ack==2)) {
            // Explicit opt-in on each secured connection. Old apps keep v2 frames.
            compactMode=ack;
        } else if (op==3) {
            statusPending=true; sentSequence=0; lastContact=now;
        } else if (requested==stream && op==8 && ack<=100) {
            // Phone file usage only. Never changes vehicle requests or limits.
            phoneStorageWarning=ack>=90; phoneStorageAt=now;
        } else if (requested==stream && op==2) {
            active=false; statusPending=true; lastContact=now;
        } else if (requested==stream && op==5 && ack==0) {
            // Only after the user explicitly saves this stream as interrupted.
            active=false; samples.clear(); sentSequence=0;
            statusPending=true; lastContact=now;
        } else if (requested==stream && op==4) {
            if (ack<=highestSent && samples.acknowledgeThrough(stream, ack)) { lastProgress=now; }
            lastContact=now;
        }
    }
    // Bound disconnected collection; no persistent storage is promised.
    if (active && (uint32_t(now-lastContact)>60000 || uint32_t(now-epoch)>=86400000)) {
        active=false; statusPending=true;
    }
    serviceVehicle(now);
    if(active && streamSimulation) {
        // Millisecond phase accumulator: exact 200 or 400 combined samples/s.
        uint32_t producedTarget=uint64_t(uint32_t(now-epoch))*simulationRate/1000;
        for(unsigned i=0;i<4 && sequence<producedTarget;i++)simulatedSample(now);
    }
    if (connected && authenticated && (!notifyBackoff || uint32_t(now-notifyRetryAt)>=10)) {
        notifyBackoff=false;
        if (statusPending || uint32_t(now-lastStatus)>1000) {
            uint8_t health[]={uint8_t(streamSimulation?0:collector.identity),uint8_t(samples.size()),uint8_t(samples.size()>>8),uint8_t(collector.failures>255?255:collector.failures)};
            if(notifyPacket(packetV2(0,(streamSimulation?1:sourceFlag)|(active?2:0)|(!streamSimulation && collector.backpressure?4:0),stream,sequence,uint32_t(now-epoch)>86400000?86400000:now-epoch,health,4))) {
                statusPending=false; lastStatus=now;
            } else {
                // Preserve status-before-data ordering on START/RESUME.
                delay(2);return;
            }
        }
        if(uint32_t(now-lastProgress)>=500 && uint32_t(now-lastSend)>=500)sentSequence=0;
        // Pipeline durable batches; never discard a sample on stack acceptance.
        if(const Packet* p=nextNotification(samples,sentSequence)) {
            // At most 20 ms of aggregation latency while acquiring. Drain without
            // waiting after STOP. No downsampling or changes to raw value bytes.
            if(compactMode && peerMTU>=32 && active && uint32_t(now-epoch-get32(p->bytes+12))<20) {
                delay(2);return;
            }
            const auto packed=compactMode==2?orderedNotification(samples,sentSequence,peerMTU-3):
                (compactMode==1?compactNotification(samples,sentSequence,peerMTU-3):CompactFrame{});
            const bool usePacked=compactMode==2?packed.count>0:(packed.count>=2 && packed.size<packed.count*packetSize);
            if(usePacked?notifyBytes(packed.bytes,packed.size):notifyPacket(*p)) {
                const uint32_t seq=usePacked?packed.lastSequence:get32(p->bytes+8);
                sentSequence=seq;if(seq>highestSent)highestSent=seq;lastSend=now;
                sentMeasurements+=usePacked?packed.count:1;if(usePacked)++packedFrames;
            }
        }
    }
    delay(2);
}
