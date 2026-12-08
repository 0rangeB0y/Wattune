#pragma once
#include <stdint.h>
#include <stddef.h>
namespace Wattune {
struct Measurement { uint8_t id,service; uint16_t address; uint8_t tid,width; uint16_t period; };
constexpr Measurement measurements[]={
    {1,1,0x000c,0,2,50}, // rpm
    {2,1,0x000d,0,1,50}, // speed
    {3,1,0x0004,0,1,1000}, // load
    {4,1,0x0011,0,1,1000}, // throttle
    {5,1,0x000b,0,1,1000}, // map
    {6,1,0x0005,0,1,2000}, // coolant
    {7,1,0x000f,0,1,2000}, // intake
    {8,1,0x0042,0,2,2000}, // voltage
    {9,1,0x0046,0,1,5000}, // ambient
    {10,1,0x0033,0,1,5000}, // baro
    {11,1,0x002f,0,1,5000}, // fuel
    {12,1,0x0006,0,1,2000}, // short_trim
    {13,1,0x0007,0,1,5000}, // long_trim
    {14,1,0x000e,0,1,2000}, // timing
    {15,1,0x005c,0,1,5000}, // oil
    {16,1,0x0001,0,4,10000}, // faults
    {17,1,0x004c,0,1,1000}, // throttle_command
    {18,1,0x0045,0,1,1000}, // throttle_relative
    {19,1,0x0043,0,2,1000}, // absolute_load
    {20,1,0x003c,0,2,3000}, // catalyst_temperature
    {21,1,0x0062,0,1,2000}, // torque_percent
    {22,1,0x0063,0,2,10000}, // torque_reference
    {23,34,0xf40c,0,2,100}, // vw_engine_speed
    {24,34,0x1070,0,2,100}, // vw_pedal
    {25,34,0x20ba,0,2,100}, // vw_throttle
    {26,34,0x13a0,0,2,100}, // vw_injection_time
    {27,34,0x2028,0,2,1000}, // vw_lpfp_duty
    {28,34,0x209a,0,2,1000}, // vw_hpfp_volume
    {29,34,0x2004,0,2,100}, // vw_ignition_average
    {30,34,0x210f,0,2,1000}, // vw_gear_code
    {31,34,0x202a,0,2,100}, // vw_boost_actual
    {32,34,0x2029,0,2,100}, // vw_boost_target
    {33,34,0x39c0,0,2,100}, // vw_manifold_actual
    {34,34,0x39c1,0,2,1000}, // vw_manifold_target
    {35,34,0x200a,0,2,100}, // vw_knock_1
    {36,34,0x200b,0,2,100}, // vw_knock_2
    {37,34,0x200c,0,2,100}, // vw_knock_3
    {38,34,0x200d,0,2,100}, // vw_knock_4
    {39,34,0x10c0,0,2,100}, // vw_lambda_actual
    {40,34,0xf444,0,2,100}, // vw_lambda_target
    {41,34,0x2027,0,2,100}, // vw_rail_actual
    {42,34,0x293b,0,2,100}, // vw_rail_target
    {43,34,0x2025,0,2,2000}, // vw_low_fuel_actual
    {44,34,0x2932,0,2,2000}, // vw_low_fuel_target
    {45,34,0x39a2,0,2,1000}, // vw_wastegate_actual
    {46,34,0x39a3,0,2,1000}, // vw_wastegate_target
    {47,34,0x437c,0,2,1000}, // vw_torque_actual
    {48,34,0x4380,0,2,1000}, // vw_torque_target
    {49,34,0x202f,0,2,5000}, // vw_oil_temperature
    {50,34,0x2904,0,2,3000}, // vw_misfires_total
    {51,34,0x201e,0,2,2000}, // vw_cam_intake
    {52,34,0x201a,0,2,2000}, // vw_cam_exhaust
    {53,34,0x2032,0,2,1000}, // vw_airflow
    {54,6,0x00a2,12,2,10000}, // m6_misfires_1
    {55,6,0x00a2,11,2,10000}, // m6_misfire_average_1
    {56,6,0x00a3,12,2,10000}, // m6_misfires_2
    {57,6,0x00a3,11,2,10000}, // m6_misfire_average_2
    {58,6,0x00a4,12,2,10000}, // m6_misfires_3
    {59,6,0x00a4,11,2,10000}, // m6_misfire_average_3
    {60,6,0x00a5,12,2,10000}, // m6_misfires_4
    {61,6,0x00a5,11,2,10000}, // m6_misfire_average_4
    {62,0,0x0000,0,4,1000}, // air_charge
};
constexpr size_t measurementCount=sizeof(measurements)/sizeof(measurements[0]);
constexpr const Measurement* measurement(uint8_t id) { return id && id<=measurementCount ? &measurements[id-1] : nullptr; }
}
