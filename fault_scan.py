"""Read-only whole-profile scan through Wattune FAULTSCAN (no raw TX API)."""
import argparse,datetime,json,pathlib,time
import serial
from serial.tools import list_ports

def obd_code(a,b):return 'PCBU'[a>>6]+str((a>>4)&3)+f'{a&15:X}{b:02X}'
def decode_row(row):
    out=dict(row)
    if row['status']!='ok':return out
    req=bytes.fromhex(row['request']);data=bytes.fromhex(row['response'])
    if not data or data[0]!=req[0]+0x40:raise ValueError('Unexpected positive response')
    if req[0] in (3,7,10):
        if len(data)<2:raise ValueError('Missing OBD DTC count')
        count=data[1];end=2+2*count
        if len(data)<end or any(data[end:]):raise ValueError('Inconsistent OBD DTC count/length')
        out['codes']=[obd_code(*data[i:i+2]) for i in range(2,end,2)]
        out['category']={3:'stored_emissions',7:'pending_emissions',10:'permanent_emissions'}[req[0]]
    elif req[:2]==bytes([0x19,1]):
        if len(data)!=6 or data[1]!=1:raise ValueError('Malformed UDS DTC count')
        out.update(status_mask=data[2],format_identifier=data[3],count=int.from_bytes(data[4:6],'big'))
    elif req[:2]==bytes([0x19,2]):
        if len(data)<3 or data[1]!=2 or (len(data)-3)%4:raise ValueError('Malformed UDS DTC list')
        out['status_mask']=data[2]
        out['codes']=[{'raw_dtc':data[i:i+3].hex().upper(),'status':data[i+3],
          'test_failed':bool(data[i+3]&1) if data[2]&1 else None,
          'pending':bool(data[i+3]&4) if data[2]&4 else None,
          'confirmed':bool(data[i+3]&8) if data[2]&8 else None,
          'warning_requested':bool(data[i+3]&128) if data[2]&128 else None} for i in range(3,len(data),4)]
    elif req==bytes([1,1]):
        if len(data)!=6:raise ValueError('Malformed emissions status')
        out.update(mil=bool(data[2]&128),emissions_count=data[2]&127)
    return out

def scan_completed(line):
    """An END marker also accompanies a failed precondition; it is not success."""
    fields=dict(word.split('=',1) for word in line.split()[2:] if '=' in word)
    return fields.get('steps') == fields.get('expected') == '89'

def main():
    parser=argparse.ArgumentParser();parser.add_argument('--port',default='COM5');parser.add_argument('--output',required=True);args=parser.parse_args()
    allowed=[p.device for p in list_ports.comports() if (p.vid,p.pid,p.serial_number)==(0x10c4,0xea60,'02728B93')]
    if args.port not in allowed:raise RuntimeError('Known A0 not found')
    s=serial.Serial(None,1000000,timeout=.1,write_timeout=1);s.dtr=False;s.rts=False;s.port=args.port;s.open()
    report={'started_utc':datetime.datetime.now(datetime.timezone.utc).isoformat(),'profile':'GLI-27-candidate-modules-v1','rows':[],'scan_finished':False,'all_vehicle_modules_verified':False}
    path=pathlib.Path(args.output);path.parent.mkdir(parents=True,exist_ok=True)
    try:
        s.reset_input_buffer();s.write(b'WATTUNE?\r');time.sleep(.4);state=s.read(s.in_waiting).decode('ascii',errors='replace')
        if 'mode=live' not in state or 'active=0 identity=' not in state or 'FAULTS revision=1' not in state:raise RuntimeError('Updated idle/live firmware not verified')
        report['adapter_status']=state;s.write(b'FAULTSCAN\r');deadline=time.monotonic()+165
        while time.monotonic()<deadline:
            line=s.readline().decode('ascii',errors='replace').strip()
            if not line:continue
            if line.startswith('FAULT {'):
                row=json.loads(line[6:]);row['received_utc']=datetime.datetime.now(datetime.timezone.utc).isoformat()
                try:row=decode_row(row)
                except ValueError as e:row['decode_error']=str(e)
                report['rows'].append(row)
                if row['module']!='Preflight':print(row['module'],row['request'],row['status'],'records',len(row.get('codes',[])),row.get('decode_error',''),flush=True)
                path.write_text(json.dumps(report,indent=2),encoding='utf-8')
            elif line.startswith('FAULT END'):
                report['end']=line;report['scan_finished']=scan_completed(line)
                if not report['scan_finished']:report['error']='Scan aborted; preconditions failed or coverage incomplete'
                break
            elif line.startswith('FAULT BUSY'):raise RuntimeError('Adapter busy; no scan started')
        if not report['scan_finished'] and 'error' not in report:report['error']='No scan completion before deadline; coverage incomplete'
    except Exception as e:report['error']=str(e)
    finally:
        s.close();report['finished_utc']=datetime.datetime.now(datetime.timezone.utc).isoformat();path.write_text(json.dumps(report,indent=2),encoding='utf-8')
    print('Saved',path,'finished',report['scan_finished'],'error',report.get('error'))
if __name__=='__main__':main()
