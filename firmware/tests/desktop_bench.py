"""USB-only test: refuses to run unless the CAN-disabled bench image reports itself."""
import argparse, json, sys, time
from pathlib import Path
parser=argparse.ArgumentParser(description=__doc__)
parser.add_argument('--desktop',type=Path,required=True,help='Folder containing existing telemetry.py')
parser.add_argument('--port',required=True)
parser.add_argument('--report',type=Path,required=True)
args=parser.parse_args()
sys.path.insert(0,str(args.desktop))
from telemetry import A0
from uds import UDS_CHANNELS
adapter=A0(args.port); results=[]
try:
    adapter.serial.reset_input_buffer()
    adapter.serial.write(b'WATTUNE?\r')
    deadline=time.monotonic()+2; data=b''
    while time.monotonic()<deadline:
        data+=adapter.serial.read(2048)
        if b'WATTUNE wire=2 mode=bench' in data:break
    assert b'WATTUNE wire=2 mode=bench' in data, 'Refusing tests: bench image not confirmed'
    start=time.monotonic()
    for i in range(50):
        assert adapter.query(1,12)==bytes.fromhex('0c80')
        assert adapter.query(1,13)==b'\x19'
    results.append({'test':'100 alternating RPM/speed reads','seconds':round(time.monotonic()-start,3)})
    assert adapter.query(9,2)==b'\x01TESTBENCH00000000'
    results.append({'test':'multi-frame VIN response','passed':True})
    for count in (1,3,4,8):
        dids=[c.did for c in list(UDS_CHANNELS.values())[:count]]
        assert adapter.read_dids(dids)=={d:b'\x12\x34' for d in dids}
        results.append({'test':f'{count} grouped UDS identifiers','passed':True})
    from monitors import decode_monitor
    assert {k:v['value'] for k,v in decode_monitor(0xa2,adapter.read_monitor(0xa2)).items()} == {'m6_misfire_average_1':2,'m6_misfires_1':2}
    results.append({'test':'multi-frame Mode 06 response','passed':True})
    # Same requests, conservative host flow-control separation.
    adapter.rx_stmin=10
    assert adapter.query(9,2)==b'\x01TESTBENCH00000000'
    results.append({'test':'10 ms host flow control','passed':True})
    adapter.serial.reset_input_buffer();adapter.buffer=''
    adapter.serial.write(b'WATTUNE?\r');time.sleep(.1)
    status=adapter.serial.read(2048).decode(errors='replace')
    assert 'timeouts=0' in status and 'rejected=0' in status
    results.append({'test':'gateway status','value':status.strip()})
finally:adapter.close()
report={'source':'CAN-disabled simulated ECU on actual A0, existing desktop transport unmodified','results':results}
args.report.write_text(json.dumps(report,indent=2))
print(json.dumps(report,indent=2))
