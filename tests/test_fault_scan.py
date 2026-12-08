import unittest
from fault_scan import decode_row, scan_completed

def row(req,resp,status='ok'):
 return {'request':req,'response':resp,'status':status,'module':'Engine'}
class FaultDecoderTests(unittest.TestCase):
 def test_stored_pending_permanent(self):
  for req,resp,category in [('03','430201710300','stored_emissions'),('07','470101710000','pending_emissions'),('0A','4A00','permanent_emissions')]:
   r=decode_row(row(req,resp));self.assertEqual(r['category'],category)
  self.assertEqual(decode_row(row('03','430201710300'))['codes'],['P0171','P0300'])
 def test_bad_count_not_clear(self):
  for data in ('430101','43000171','43'):
   with self.assertRaises(ValueError):decode_row(row('03',data))
 def test_status_bits_and_raw_code(self):
  r=decode_row(row('1902FF','5902AF1234568D'))
  c=r['codes'][0];self.assertEqual(c['raw_dtc'],'123456');self.assertTrue(c['warning_requested']);self.assertTrue(c['test_failed']);self.assertTrue(c['pending']);self.assertTrue(c['confirmed'])
 def test_empty_and_malformed_uds(self):
  self.assertEqual(decode_row(row('1902FF','5902FF'))['codes'],[])
  with self.assertRaises(ValueError):decode_row(row('1902FF','5902FF1234'))
 def test_count_format_retained(self):
  r=decode_row(row('1901FF','5901AF010002'));self.assertEqual(r['count'],2);self.assertEqual(r['format_identifier'],1)
 def test_no_response_not_no_codes(self):
  r=decode_row(row('1902FF','','no_response'));self.assertNotIn('codes',r)
 def test_unavailable_flags_are_unknown(self):
  c=decode_row(row('1902AF','59021900010B09'))['codes'][0]
  self.assertTrue(c['test_failed']);self.assertTrue(c['confirmed'])
  self.assertIsNone(c['pending']);self.assertIsNone(c['warning_requested'])
 def test_aborted_end_is_not_completed_scan(self):
  self.assertTrue(scan_completed('FAULT END steps=89 expected=89'))
  self.assertFalse(scan_completed('FAULT END steps=1 expected=89'))
  self.assertFalse(scan_completed('FAULT END'))
if __name__=='__main__':unittest.main()
