#!/usr/bin/env python3
"""Run the real UKI builder and mkinitcpio hook with isolated file fixtures."""
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import tarfile
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('firmware', ROOT/'builder/qualcomm/early-firmware.py')
firmware = importlib.util.module_from_spec(spec)
spec.loader.exec_module(firmware)


def dtb(compatible='qcom,x1e80100-adsp-pas', name='qcom/vendor/adsp.mbn',
        zap=None, zap_status='okay', gpu_status='okay'):
    strings = b'model\0compatible\0firmware-name\0status\0'
    data = bytearray()
    def word(n): data.extend(struct.pack('>I', n))
    def text(value):
        data.extend(value); data.extend(bytes(-len(data) % 4))
    def prop(offset, value):
        word(3); word(len(value)); word(offset); text(value)
    word(1); text(b'\0'); prop(0, b'Test board\0')
    word(1); text(b'remoteproc@1000\0')
    prop(6, compatible.encode()+b'\0'); prop(17, name.encode()+b'\0')
    word(2)
    if zap is not None:
        word(1); text(b'gpu@3d00000\0')
        prop(31, gpu_status.encode()+b'\0')
        word(1); text(b'zap-shader\0')
        prop(17, zap.encode()+b'\0')
        prop(31, zap_status.encode()+b'\0')
        word(2); word(2)
    word(2); word(9)
    return struct.pack('>10I', 0xd00dfeed,56+len(data)+len(strings),56,56+len(data),40,17,16,0,len(strings),len(data))+bytes(16)+data+strings


class FirmwareTests(unittest.TestCase):
    def test_x1_and_x2_owners(self):
        result=firmware.firmware_inventory([dtb(),dtb('qcom,glymur-soccp-pas','qcom/soccp.mbn')])
        self.assertEqual(result[0]['required'], ['qcom/vendor/adsp.mbn'])
        self.assertEqual(result[1]['required'], [])
        self.assertEqual(result[1]['optional'], ['qcom/soccp.mbn'])

    def test_invalid_tree_stops_build(self):
        with self.assertRaises(RuntimeError): firmware.firmware_inventory([dtb()[:-5]])
        with self.assertRaises(RuntimeError): firmware.firmware_inventory([dtb('other,processor')])

    def test_cli_lists_exact_firmware_and_rejects_escape(self):
        with tempfile.TemporaryDirectory() as name:
            root=Path(name); blob=root/'board.dtb'; manifest=root/'dtbs'
            manifest.write_text(str(blob)+'\n')
            blob.write_bytes(dtb())
            result=subprocess.run(['python3',str(ROOT/'builder/qualcomm/early-firmware.py'),str(manifest)],capture_output=True,text=True)
            self.assertEqual(result.returncode,0,result.stderr)
            self.assertEqual(result.stdout,'qcom/vendor/adsp.mbn\n')
            blob.write_bytes(dtb(name='../private'))
            result=subprocess.run(['python3',str(ROOT/'builder/qualcomm/early-firmware.py'),str(manifest)],capture_output=True,text=True)
            self.assertNotEqual(result.returncode,0)
            self.assertIn('Unsafe',result.stderr)

    def test_cli_required_leaves_out_optional_firmware(self):
        with tempfile.TemporaryDirectory() as name:
            root=Path(name); manifest=root/'dtbs'
            (root/'x1.dtb').write_bytes(dtb())
            (root/'glymur.dtb').write_bytes(dtb('qcom,glymur-soccp-pas','qcom/soccp.mbn'))
            manifest.write_text(f'{root}/x1.dtb\n{root}/glymur.dtb\n')
            script=str(ROOT/'builder/qualcomm/early-firmware.py')
            result=subprocess.run(['python3',script,str(manifest)],capture_output=True,text=True)
            self.assertEqual(result.stdout,'qcom/soccp.mbn\nqcom/vendor/adsp.mbn\n',result.stderr)
            result=subprocess.run(['python3',script,'--required',str(manifest)],capture_output=True,text=True)
            self.assertEqual(result.stdout,'qcom/vendor/adsp.mbn\n',result.stderr)

    def test_zap_shaders_lists_only_enabled_gpu_zap_nodes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            a = root / 'a.dtb'
            b = root / 'b.dtb'
            c = root / 'c.dtb'
            a.write_bytes(dtb(name='qcom/vendor/adsp.mbn', zap='qcom/x1p42100/ASUSTeK/zenbook/qcdxkmsucpurwa.mbn'))
            b.write_bytes(dtb(name='qcom/other/adsp.mbn', zap='qcom/disabled/qcdxkmsuc.mbn', zap_status='disabled'))
            c.write_bytes(dtb(name='qcom/other2/adsp.mbn', zap='qcom/disabled-parent/qcdxkmsuc.mbn', gpu_status='disabled'))
            manifest = root / 'dtbs.list'
            manifest.write_text(f'{a}\n{b}\n{c}\n')
            script = str(ROOT / 'builder/qualcomm/early-firmware.py')
            result = subprocess.run(['python3', script, '--zap-shaders', str(manifest)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, 'qcom/x1p42100/ASUSTeK/zenbook/qcdxkmsucpurwa.mbn\n')


class StageMediumFirmwareTests(unittest.TestCase):
    """Run the real medium-firmware staging against synthetic packages."""

    SCRIPT=ROOT/'builder/qualcomm/stage-medium-firmware.sh'
    DTBS='boot/dtbs/linux-omarchy/qcom/'
    FW='usr/lib/firmware/qcom/'

    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.root=Path(self.tmp.name); self.out=self.root/'out'

    def package(self,name,files,links=()):
        path=self.root/name
        with tarfile.open(path,'w') as tar:
            for member,data in files.items():
                info=tarfile.TarInfo(member); info.size=len(data); tar.addfile(info,io.BytesIO(data))
            for member,target in links:
                info=tarfile.TarInfo(member); info.type=tarfile.SYMTYPE; info.linkname=target; tar.addfile(info)
        return str(path)

    def stage(self,kernel,*packages,trees=(),zap_out=None,zap_manifest=None):
        flags=[arg for package in trees for arg in ('--trees',package)]
        if zap_out is not None:
            flags.extend(['--zap-out',str(zap_out)])
        if zap_manifest is not None:
            flags.extend(['--zap-manifest',str(zap_manifest)])
        return subprocess.run(['bash',str(self.SCRIPT),*flags,kernel,str(self.out),*packages],capture_output=True,text=True)

    def staged(self):
        return sorted(str(p.relative_to(self.out)) for p in self.out.rglob('*') if p.is_file())

    def test_stages_what_the_device_trees_require_whatever_its_name(self):
        kernel=self.package('kernel.pkg.tar',{
            self.DTBS+'x1e80100-vendor-laptop.dtb':dtb(name='qcom/vendor/qcadsp8380.mbn'),
            # Named nothing like qcadsp*: a name pattern would miss it.
            self.DTBS+'x1p42100-other-laptop.dtb':dtb(name='qcom/other/audio-dsp.mbn'),
            self.DTBS+'x1e80100-vendor-laptop-el2.dtb':dtb(name='qcom/el2/qcadsp8380.mbn'),
            self.DTBS+'sm8550-phone.dtb':dtb(name='qcom/phone/qcadsp8550.mbn'),
        })
        vendor=self.package('vendor.pkg.tar',{self.FW+'vendor/qcadsp8380.mbn.xz':b'vendor adsp',
                                              self.FW+'vendor/qccdsp8380.mbn.xz':b'cdsp'})
        other=self.package('other.pkg.tar',{self.FW+'other/audio-dsp.mbn.zst':b'other adsp'})
        el2=self.package('el2.pkg.tar',{self.FW+'el2/qcadsp8380.mbn':b'el2'})
        phone=self.package('phone.pkg.tar',{self.FW+'phone/qcadsp8550.mbn':b'phone'})
        result=self.stage(kernel,vendor,other,el2,phone)
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertEqual(self.staged(),['SHA256SUMS','qcom/other/audio-dsp.mbn.zst','qcom/vendor/qcadsp8380.mbn.xz'])
        self.assertIn('2 files',result.stdout)

    def test_zap_out_stages_oem_gpu_zap_shaders_separately_from_medium_adsp(self):
        kernel=self.package('kernel.pkg.tar',{
            self.DTBS+'x1p42100-asus-zenbook-14-ux3480qa.dtb':dtb(
                name='qcom/x1p42100/ASUSTeK/zenbook/qcadsp8380.mbn',
                zap='qcom/x1p42100/ASUSTeK/zenbook/qcdxkmsucpurwa.mbn',
            ),
        })
        oem=self.package('oem.pkg.tar',{
            self.FW+'x1p42100/ASUSTeK/zenbook/qcadsp8380.mbn.xz':b'adsp',
            self.FW+'x1p42100/ASUSTeK/zenbook/qcdxkmsucpurwa.mbn.xz':b'zap',
            self.FW+'x1p42100/ASUSTeK/zenbook/qcvss8380.mbn.xz':b'vpu',
        })
        zap_out=self.root/'live-fw'
        (zap_out/'preexisting.bin').parent.mkdir(parents=True,exist_ok=True)
        (zap_out/'preexisting.bin').write_bytes(b'keep')
        zap_manifest=self.root/'qcom-live-zap.list'
        result=self.stage(kernel,oem,zap_out=zap_out,zap_manifest=zap_manifest)
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertIn('1 GPU zap-shader files staged',result.stdout)
        # Medium ADSP directory has only the required ADSP blob and its SHA256SUMS.
        self.assertEqual(self.staged(),['SHA256SUMS','qcom/x1p42100/ASUSTeK/zenbook/qcadsp8380.mbn.xz'])
        # Live firmware directory receives only the tiny GPU zap shader, not ADSP or VPU.
        zap_files=sorted(str(p.relative_to(zap_out)) for p in zap_out.rglob('*') if p.is_file())
        self.assertEqual(zap_files,['preexisting.bin','qcom/x1p42100/ASUSTeK/zenbook/qcdxkmsucpurwa.mbn.xz'])
        self.assertEqual(zap_manifest.read_text(),'qcom/x1p42100/ASUSTeK/zenbook/qcdxkmsucpurwa.mbn.xz\n')

    def test_sha256sums_is_what_the_boot_hook_reads(self):
        kernel=self.package('kernel.pkg.tar',{self.DTBS+'x1e80100-vendor-laptop.dtb':dtb(name='qcom/vendor/adsp.mbn')})
        vendor=self.package('vendor.pkg.tar',{self.FW+'vendor/adsp.mbn.xz':b'adsp'})
        result=self.stage(kernel,vendor)
        self.assertEqual(result.returncode,0,result.stderr)
        # early-startup reads "<sum> <name>" with the name relative to qcom-firmware/.
        line=(self.out/'SHA256SUMS').read_text()
        self.assertRegex(line,r'^[0-9a-f]{64}  qcom/vendor/adsp\.mbn\.xz\n$')
        check=subprocess.run(['sha256sum','-c','SHA256SUMS'],cwd=self.out,capture_output=True,text=True)
        self.assertEqual(check.returncode,0,check.stdout+check.stderr)

    def test_device_tree_selection_matches_the_live_uki(self):
        def loop(path):
            lines=[l.strip() for l in path.read_text().splitlines() if l.strip().startswith('for dtb in "$dtb_dir"/')]
            self.assertEqual(len(lines),1,path); return lines[0]
        self.assertEqual(loop(self.SCRIPT),loop(ROOT/'builder/qualcomm/live-uki.sh'))

    def test_a_symlinked_firmware_file_fails_the_build(self):
        kernel=self.package('kernel.pkg.tar',{self.DTBS+'x1e80100-vendor-laptop.dtb':dtb(name='qcom/vendor/adsp.mbn')})
        vendor=self.package('vendor.pkg.tar',{self.FW+'vendor/real.mbn.xz':b'adsp'},
                            links=((self.FW+'vendor/adsp.mbn.xz','real.mbn.xz'),))
        result=self.stage(kernel,vendor)
        self.assertNotEqual(result.returncode,0)
        self.assertIn('symlink',result.stderr)

    def test_stream_tar_drains_trailing_padding_beyond_pipe_buffer(self):
        ext_spec = importlib.util.spec_from_file_location(
            'extract_firmware', ROOT / 'builder/qualcomm/extract-firmware.py'
        )
        ext = importlib.util.module_from_spec(ext_spec)
        ext_spec.loader.exec_module(ext)

        fake_bin = self.root / 'fake-bin'
        fake_bin.mkdir()
        fake_bsdtar = fake_bin / 'bsdtar'
        fake_bsdtar.write_text(
            "#!/usr/bin/env python3\n"
            "import io, sys, tarfile\n"
            "buf = io.BytesIO()\n"
            "with tarfile.open(fileobj=buf, mode='w') as tf:\n"
            "    info = tarfile.TarInfo('usr/lib/firmware/qcom/test.mbn')\n"
            "    payload = b'ok'\n"
            "    info.size = len(payload)\n"
            "    tf.addfile(info, io.BytesIO(payload))\n"
            "try:\n"
            "    sys.stdout.buffer.write(buf.getvalue())\n"
            "    # Write >64 KiB of trailing padding after the tar EOF blocks so a\n"
            "    # reader that closes stdout early triggers BrokenPipeError.\n"
            "    sys.stdout.buffer.write(b'\\0' * (256 * 1024))\n"
            "    sys.stdout.buffer.flush()\n"
            "except BrokenPipeError:\n"
            "    sys.stderr.write('bsdtar: Write error\\n')\n"
            "    sys.exit(1)\n"
        )
        fake_bsdtar.chmod(0o755)

        seen = []
        old_path = os.environ.get('PATH', '')
        os.environ['PATH'] = f"{fake_bin}:{old_path}"
        try:
            ext._stream_tar('dummy.pkg', lambda _tf, m: seen.append(m.name))
        finally:
            os.environ['PATH'] = old_path
        self.assertEqual(seen, ['usr/lib/firmware/qcom/test.mbn'])

    def test_symlink_followed_by_regular_file_cannot_overwrite_outside_file(self):
        sentinel=self.root/'outside-sentinel.txt'
        sentinel.write_bytes(b'intact')
        kernel=self.package('kernel.pkg.tar',{self.DTBS+'x1e80100-vendor-laptop.dtb':dtb(name='qcom/vendor/adsp.mbn')})
        vendor=self.root/'evil-vendor.pkg.tar'
        with tarfile.open(vendor,'w') as archive:
            link=tarfile.TarInfo(self.FW+'vendor/adsp.mbn.xz')
            link.type=tarfile.SYMTYPE; link.linkname=str(sentinel)
            archive.addfile(link)
            info=tarfile.TarInfo(self.FW+'vendor/adsp.mbn.xz')
            payload=b'overwritten'
            info.size=len(payload)
            archive.addfile(info,io.BytesIO(payload))
        result=self.stage(kernel,vendor)
        self.assertNotEqual(result.returncode,0)
        self.assertIn('symlink',result.stderr)
        self.assertEqual(sentinel.read_bytes(),b'intact')

    def test_nothing_to_stage_fails_the_build(self):
        kernel=self.package('kernel.pkg.tar',{self.DTBS+'x1e80100-vendor-laptop.dtb':dtb(name='qcom/vendor/adsp.mbn')})
        unrelated=self.package('unrelated.pkg.tar',{self.FW+'elsewhere/adsp.mbn':b'x'})
        result=self.stage(kernel,unrelated)
        self.assertNotEqual(result.returncode,0)

    def test_a_kernel_without_snapdragon_trees_fails_the_build(self):
        kernel=self.package('kernel.pkg.tar',{self.DTBS+'sm8550-phone.dtb':dtb()})
        result=self.stage(kernel)
        self.assertNotEqual(result.returncode,0)

    def test_trees_come_from_the_package_the_kernel_depends_on_for_them(self):
        # The kernel ships no trees; linux-omarchy-dtbs has them.
        kernel=self.package('kernel.pkg.tar',{'usr/lib/modules/7.3.0/vmlinuz':b'kernel'})
        trees=self.package('trees.pkg.tar',{self.DTBS+'x1e80100-vendor-laptop.dtb':dtb(name='qcom/vendor/adsp.mbn')})
        vendor=self.package('vendor.pkg.tar',{self.FW+'vendor/adsp.mbn.xz':b'adsp'})
        result=self.stage(kernel,vendor,trees=(trees,))
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertEqual(self.staged(),['SHA256SUMS','qcom/vendor/adsp.mbn.xz'])

    def test_no_trees_in_any_package_fails_the_build(self):
        kernel=self.package('kernel.pkg.tar',{'usr/lib/modules/7.3.0/vmlinuz':b'kernel'})
        trees=self.package('trees.pkg.tar',{'usr/share/doc/trees/README':b'none'})
        vendor=self.package('vendor.pkg.tar',{self.FW+'vendor/adsp.mbn.xz':b'adsp'})
        result=self.stage(kernel,vendor,trees=(trees,))
        self.assertNotEqual(result.returncode,0)
        self.assertIn('no Snapdragon device trees in kernel.pkg.tar trees.pkg.tar',result.stderr)


class BuildTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.root=Path(self.tmp.name)
        for directory in ('bin','boot/dtbs/test/qcom','hwids'):
            (self.root/directory).mkdir(parents=True)
        self.config=self.root/'archiso.conf'; self.config.write_text('HOOKS=(base udev archiso)\n')
        self.kernel=self.root/'boot/vmlinuz-test'; self.kernel.write_bytes(b'kernel')
        self.initrd=self.root/'boot/initramfs-test.img'; self.initrd.write_bytes(b'original initramfs')
        self.env=os.environ | {'PATH':str(self.root/'bin')+':'+os.environ['PATH'], 'TEST_ROOT':str(self.root)}

    def executable(self,name,text):
        path=self.root/'bin'/name; path.write_text(text); path.chmod(0o755)

    def builder(self):
        code=(ROOT/'builder/qualcomm/live-uki.sh').read_text()
        for old,new in (('/usr/lib/systemd/boot/hwids/aa64',str(self.root/'hwids')),('/usr/lib/systemd-stub-omarchy',str(self.root/'stub')),('/boot/',str(self.root/'boot')+'/'),('/etc/mkinitcpio.conf.d/archiso.conf',str(self.config)),('/usr/lib/modules',str(self.root/'modules'))):
            code=code.replace(old,new)
        self.executable('builder',code)
        self.executable('mkinitcpio','''#!/usr/bin/env python3
import json,os,pathlib,sys
root=pathlib.Path(os.environ['TEST_ROOT']); args=sys.argv[1:]
(root/'mkinitcpio-call.json').write_text(json.dumps({'args':args,'dtbs':pathlib.Path(os.environ['OMARCHY_QCOM_DTBS_FILE']).read_text(),'conf':pathlib.Path(args[args.index('-c')+1]).read_text()}))
if os.environ.get('FAIL_MKINITCPIO'): sys.exit(23)
pathlib.Path(args[args.index('-g')+1]).write_bytes(b'Qualcomm initramfs')
''')
        self.executable('ukify','''#!/usr/bin/env python3
import json,os,pathlib,sys
root=pathlib.Path(os.environ['TEST_ROOT']); args=sys.argv[1:]
if args[0]=='build':
 assert not any(x.startswith('--initrd=') for x in args), f'unexpected --initrd in {args}'
 (root/'ukify-call.json').write_text(json.dumps(args))
 output=pathlib.Path(next(x.split('=',1)[1] for x in args if x.startswith('--output=')))
 output.write_bytes(b'UKI')
 if os.environ.get('UKI_BYTES'):
  with open(output,'r+b') as f: f.truncate(int(os.environ['UKI_BYTES']))
else:
 args=json.loads((root/'ukify-call.json').read_text()); print('.hwids:')
 if os.environ.get('FAKE_INITRD_SECTION'): print('.initrd:')
 for arg in args:
  if arg.startswith('--devicetree-auto='): print('.dtbauto:')
''')
        return subprocess.run([str(self.root/'bin/builder'),'test'],env=self.env,capture_output=True,text=True)

    def test_dedicated_initramfs_keeps_direct_boot_untouched(self):
        dtb_root=self.root/'boot/dtbs/test/qcom'
        for name in ('x1-test.dtb','purwa-test.dtb','glymur-test.dtb','mahua-test.dtb','kalambo-test.dtb','sc8180x-test.dtb','sdm850-test.dtb','msm8998-lenovo-test.dtb','sc7180-acer-test.dtb','sc7180-samsung-test.dtb','sc7180-tcl-test.dtb','sc7180-trogdor-test.dtb','sc7280-hp-test.dtb','sc7280-samsung-test.dtb','x1-test-el2.dtb','sm8550-test.dtb'):
            (dtb_root/name).write_bytes(b'dtb')
        result=self.builder(); self.assertEqual(result.returncode,0,result.stderr)
        self.assertEqual(self.initrd.read_bytes(),b'original initramfs')
        self.assertEqual((self.root/'boot/initramfs-test-qcom.img').read_bytes(),b'Qualcomm initramfs')
        self.assertEqual((self.root/'boot/omarchy-live.efi').read_bytes(),b'UKI')
        call=json.loads((self.root/'mkinitcpio-call.json').read_text())
        self.assertIn('qcom_early_startup',call['args'])
        self.assertNotEqual(call['args'][call['args'].index('-c')+1],str(self.config))
        self.assertIn('COMPRESSION_OPTIONS=(-T0 -19)',call['conf'])
        self.assertNotIn('plymouth',call['conf'])
        self.assertNotIn('archiso_pxe_',call['conf'])
        self.assertIn('x1-test.dtb',call['dtbs']); self.assertIn('glymur-test.dtb',call['dtbs']); self.assertIn('mahua-test.dtb',call['dtbs']); self.assertIn('kalambo-test.dtb',call['dtbs']); self.assertIn('purwa-test.dtb',call['dtbs']); self.assertIn('sc8180x-test.dtb',call['dtbs']); self.assertIn('sdm850-test.dtb',call['dtbs']); self.assertIn('msm8998-lenovo-test.dtb',call['dtbs']); self.assertIn('sc7180-acer-test.dtb',call['dtbs']); self.assertIn('sc7180-samsung-test.dtb',call['dtbs']); self.assertIn('sc7180-tcl-test.dtb',call['dtbs']); self.assertNotIn('sc7180-trogdor-test.dtb',call['dtbs']); self.assertIn('sc7280-hp-test.dtb',call['dtbs']); self.assertIn('sc7280-samsung-test.dtb',call['dtbs'])
        self.assertNotIn('el2',call['dtbs']); self.assertNotIn('sm8550',call['dtbs'])
        self.assertFalse(Path(call['args'][call['args'].index('-g')+1]).exists())

    def test_uki_uses_the_stub_that_holds_every_tree(self):
        (self.root/'boot/dtbs/test/qcom/x1-test.dtb').write_bytes(b'dtb')
        result=self.builder(); self.assertEqual(result.returncode,0,result.stderr)
        self.assertFalse(any(x.startswith('--stub=') for x in json.loads((self.root/'ukify-call.json').read_text())))
        (self.root/'stub').mkdir(); (self.root/'stub/linuxaa64.efi.stub').write_bytes(b'stub')
        result=self.builder(); self.assertEqual(result.returncode,0,result.stderr)
        self.assertIn('--stub='+str(self.root/'stub/linuxaa64.efi.stub'),json.loads((self.root/'ukify-call.json').read_text()))

    def test_uki_prefers_zboot_vmlinuz_efi_when_present(self):
        (self.root/'boot/dtbs/test/qcom/x1-test.dtb').write_bytes(b'dtb')
        self.config.write_text('HOOKS=(base udev archiso archiso_pxe_common plymouth block filesystems)\nCOMPRESSION_OPTIONS=(-T0)\n')
        mod_dir=self.root/'modules/7.3.6-test'; mod_dir.mkdir(parents=True)
        (mod_dir/'pkgbase').write_text('test\n')
        zboot=mod_dir/'vmlinuz.efi'; zboot.write_bytes(b'MZzboot')
        result=self.builder(); self.assertEqual(result.returncode,0,result.stderr)
        ukify_args=json.loads((self.root/'ukify-call.json').read_text())
        self.assertIn('--linux='+str(zboot),ukify_args)
        mk_call=json.loads((self.root/'mkinitcpio-call.json').read_text())
        self.assertIn('HOOKS=(base udev archiso block filesystems)',mk_call['conf'])
        self.assertIn('COMPRESSION_OPTIONS=(-T0 -19)',mk_call['conf'])

    def test_failed_initramfs_cannot_produce_uki(self):
        (self.root/'boot/dtbs/test/qcom/x1-test.dtb').touch()
        self.env['FAIL_MKINITCPIO']='1'
        result=self.builder(); self.assertNotEqual(result.returncode,0)
        self.assertFalse((self.root/'ukify-call.json').exists())
        self.assertFalse((self.root/'boot/omarchy-live.efi').exists())
        self.assertFalse((self.root/'boot/initramfs-test-qcom.img').exists())
        self.assertEqual(self.initrd.read_bytes(),b'original initramfs')

    def test_embedded_initrd_section_fails_the_build(self):
        (self.root/'boot/dtbs/test/qcom/x1-test.dtb').write_bytes(b'dtb')
        self.env['FAKE_INITRD_SECTION']='1'
        result=self.builder(); self.assertNotEqual(result.returncode,0)
        self.assertIn('must not embed .initrd',result.stderr)
        self.assertFalse((self.root/'boot/omarchy-live.efi').exists())
        self.assertFalse((self.root/'boot/initramfs-test-qcom.img').exists())

    def test_oversized_uki_fails_the_build(self):
        (self.root/'boot/dtbs/test/qcom/x1-test.dtb').write_bytes(b'dtb')
        self.env['UKI_BYTES']=str(128*1024*1024)
        result=self.builder(); self.assertEqual(result.returncode,0,result.stderr)
        self.env['UKI_BYTES']=str(128*1024*1024+1)
        result=self.builder(); self.assertNotEqual(result.returncode,0)
        self.assertIn('over the 134217728 limit',result.stderr)

    def test_no_qualcomm_trees_does_not_rebuild_anything(self):
        result=self.builder(); self.assertEqual(result.returncode,0,result.stderr)
        self.assertFalse((self.root/'mkinitcpio-call.json').exists())
        self.assertFalse((self.root/'ukify-call.json').exists())

    def test_staging_preserves_legacy_service_alongside_early_hook(self):
        builder=(ROOT/'builder/build-iso.sh').read_text()
        start=builder.index('    # Keep the existing late-start path')
        end=builder.index('  rm -rf "$build_cache_dir/syslinux"',start)
        # The Snapdragon image's block ends inside this slice; the efivars hook after it is every image's.
        block=builder[start:end].replace('\n  fi\n','\n',1).replace('/builder/qualcomm/',str(ROOT/'builder/qualcomm')+'/')
        old=('usr/local/bin/omarchy-live-dsp','etc/systemd/system/omarchy-live-dsp.service','etc/systemd/system/multi-user.target.wants/omarchy-live-dsp.service')
        for name in old:
            path=self.root/'airootfs'/name; path.parent.mkdir(parents=True,exist_ok=True); path.write_text('old')
        result=subprocess.run(['bash','-c','build_cache_dir="$TEST_ROOT"\n'+block],env=self.env,capture_output=True,text=True)
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertEqual((self.root/'airootfs'/old[0]).read_text(),(ROOT/'builder/qualcomm/omarchy-live-dsp').read_text())
        self.assertEqual((self.root/'airootfs'/old[1]).read_text(),(ROOT/'builder/qualcomm/omarchy-live-dsp.service').read_text())
        self.assertTrue((self.root/'airootfs'/old[2]).is_symlink())
        for name in ('hooks/qcom_early_startup','install/qcom_early_startup','qcom-early-firmware.py','install/omarchy_quiet_efivars'):
            self.assertTrue((self.root/'airootfs/usr/lib/initcpio'/name).is_file())

    def test_install_hook_dependencies_and_failures(self):
        hook=(ROOT/'builder/qualcomm/early-startup-install').read_text()
        helper=self.root/'firmware.py'; helper.write_text("import sys; assert sys.argv[1] == '--required', sys.argv; print('qcom/test/adsp.mbn')\n")
        hook=hook.replace('/usr/lib/initcpio/qcom-early-firmware.py',str(helper))
        script=self.root/'install'; script.write_text(hook)
        manifest=self.root/'dtbs'; manifest.write_text('test.dtb\n')
        harness='''
declare -A _addedmodules=()
if [[ $MUX == existing ]]; then _addedmodules[msm]=1; fi
add_module() {
    echo "module $1"
    if [[ $1 == 'thunderbolt_qcom?' && $MUX == split ]]; then _addedmodules[msm]=1; fi
    [ "$1" != "$FAIL_MODULE" ]
}
add_file() { echo "file $* $(cat)"; [ "$MUX" != split ] || [ "$FAIL_FILE" != yes ]; }
add_binary() { echo "binary $1"; [ "$1" != "$FAIL_BINARY" ]; }
add_firmware() { echo "firmware $1"; }
add_runscript() { echo RUNSCRIPT; }
warning() { echo "warning $*"; }
error() { echo "error $*"; }
source "$SCRIPT"
build
'''
        env=self.env | {'SCRIPT':str(script),'OMARCHY_QCOM_DTBS_FILE':str(manifest),'FAIL_MODULE':'','FAIL_BINARY':'','MUX':'split','FAIL_FILE':''}
        result=subprocess.run(['bash','-c',harness],env=env,capture_output=True,text=True)
        self.assertEqual(result.returncode,0,result.stderr)
        for module in ('qrtr','qrtr_smd','qcom_pd_mapper','qcom_q6v5_pas','pmic_glink','pmic_glink_altmode','ucsi_glink'):
            self.assertIn('module '+module+'\n',result.stdout)
        self.assertIn('module thunderbolt_qcom?\n',result.stdout)
        self.assertIn('file - /etc/modprobe.d/omarchy-qcom-mux.conf 644 blacklist msm\n',result.stdout)
        # Don't interfere with a pre-existing KMS setup or a kernel without the split driver.
        for mode in ('existing','absent'):
            other=subprocess.run(['bash','-c',harness],env=env | {'MUX':mode},capture_output=True,text=True)
            self.assertEqual(other.returncode,0,other.stderr)
            self.assertNotIn('blacklist msm',other.stdout)
        failed=subprocess.run(['bash','-c',harness],env=env | {'FAIL_FILE':'yes'},capture_output=True,text=True)
        self.assertNotEqual(failed.returncode,0)
        self.assertNotIn('RUNSCRIPT',failed.stdout)
        self.assertIn('firmware qcom/test/adsp.mbn',result.stdout)
        for gpu_fw in ('qcom/gen70500_sqe.fw','qcom/gen70500_gmu.bin',
                       'qcom/gen71500_sqe.fw','qcom/gen71500_gmu.bin',
                       'qcom/gen80100_sqe.fw','qcom/gen80100_gmu.bin'):
            self.assertIn('firmware '+gpu_fw+'\n',result.stdout)
        self.assertIn('RUNSCRIPT',result.stdout)
        for module in ('qrtr','qrtr_smd','qcom_pd_mapper','qcom_q6v5_pas','pmic_glink','pmic_glink_altmode','ucsi_glink'):
            env['FAIL_MODULE']=module
            failed=subprocess.run(['bash','-c',harness],env=env,capture_output=True,text=True)
            self.assertNotEqual(failed.returncode,0)
            self.assertNotIn('RUNSCRIPT',failed.stdout)
        env['FAIL_MODULE']=''
        for binary in ('cat','grep','readlink','sleep','tr'):
            env['FAIL_BINARY']='/usr/bin/'+binary
            failed=subprocess.run(['bash','-c',harness],env=env,capture_output=True,text=True)
            self.assertNotEqual(failed.returncode,0)
            self.assertNotIn('RUNSCRIPT',failed.stdout)
        env['FAIL_BINARY']=''
        helper.write_text('raise RuntimeError("invalid device tree")\n')
        failed=subprocess.run(['bash','-c',harness],env=env,capture_output=True,text=True)
        self.assertNotEqual(failed.returncode,0); self.assertNotIn('RUNSCRIPT',failed.stdout)
        del env['OMARCHY_QCOM_DTBS_FILE']
        failed=subprocess.run(['bash','-c',harness],env=env,capture_output=True,text=True)
        self.assertNotEqual(failed.returncode,0); self.assertNotIn('RUNSCRIPT',failed.stdout)


class ConfiguratorFirmwareTests(unittest.TestCase):
    """Run the configurator's real firmware functions against fixtures."""

    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.root=Path(self.tmp.name)
        (self.root/'bin').mkdir()
        (self.root/'mirror').mkdir()
        self.env=os.environ | {'PATH':str(self.root/'bin')+':'+os.environ['PATH'], 'TEST_ROOT':str(self.root)}
        # Two missing files: one in a folder a maker's package provides, one not.
        self.executable('qcom-firmware-extract','''#!/bin/bash
printf '%s %s\\n' "$1" "${QCOM_FW_FIRMWARE_ROOT:-}" >>"$TEST_ROOT/fw-root-calls"
if [[ $1 == --list-missing ]]; then
  if [[ -n ${MISSING_LIST:-} ]]; then
    printf '%s\\n' $MISSING_LIST
  else
    printf '%s\\n' qcom/x1p42100/ASUSTeK/zenbook-14-ux3480qa/qcadsp8380.mbn qcom/x1e80100/VENDOR/laptop/qcadsp8380.mbn
  fi
elif [[ $1 == --stage ]]; then
  mkdir -p "$2"; echo staged >"$TEST_ROOT/stage-ran"; : >"$2/manifest"
  [[ -n ${STAGE_OUTPUT:-} ]] && printf '%s\\n' "$STAGE_OUTPUT"
  for name in ${STAGED:-}; do printf '%s windows\\n' "$name" >>"$2/manifest"; done
fi
''')
        desc=b'%NAME%\nasus-zenbook-14-ux3480qa-firmware\n\n%PROVIDES%\nqcom-firmware-x1p42100-asustek-zenbook-14-ux3480qa=20261106\n\n'
        with tarfile.open(self.root/'mirror/offline.db.tar.gz','w:gz') as tar:
            info=tarfile.TarInfo('asus-zenbook-14-ux3480qa-firmware-20261106-1/desc'); info.size=len(desc)
            tar.addfile(info,io.BytesIO(desc))
        code=(ROOT/'configs/airootfs/root/configurator').read_text()
        functions=''.join(re.search(r'^'+name+r'\(\) \{\n.*?^\}\n', code, re.S|re.M).group(0)
                          for name in ('qualcomm_firmware_root','qualcomm_firmware_uncovered','stage_qualcomm_firmware','render_firmware_notice','confirm_install'))
        for old,new in (('/var/cache/omarchy/mirror/offline',str(self.root/'mirror')),('/run/omarchy-root/image/usr/lib/firmware',str(self.root/'root-image-fw')),
                        ('/run/omarchy',str(self.root/'run/omarchy')),('/sys/firmware/devicetree/base',str(self.root/'dt'))):
            functions=functions.replace(old,new)
        (self.root/'dt').mkdir()
        self.functions=functions

    def executable(self,name,text):
        path=self.root/'bin'/name; path.write_text(text); path.chmod(0o755)

    def run_bash(self,call):
        stubs='clear_logo() { echo "clear_logo"; }\nstep() { echo "step $*"; }\nsay() { echo "say $*"; }\nt() { echo "$*"; }\nabort() { exit 99; }\n'
        return subprocess.run(['bash','-c',stubs+self.functions+call],env=self.env,capture_output=True,text=True)

    def test_firmware_a_package_covers_is_not_missing(self):
        result=self.run_bash('qualcomm_firmware_uncovered')
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertEqual(result.stdout,'qcom/x1e80100/VENDOR/laptop/qcadsp8380.mbn\n')

    def test_staging_runs_silently_before_run_omarchy_exists(self):
        self.assertFalse((self.root/'run/omarchy').exists())
        result=self.run_bash('stage_qualcomm_firmware')
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertNotIn('No such file',result.stderr)
        self.assertEqual(result.stdout,'','stage_qualcomm_firmware must not draw or flash a transient screen')
        self.assertTrue((self.root/'stage-ran').exists())
        log=(self.root/'run/omarchy/firmware-stage.log').read_text()
        self.assertIn('firmware.none',log)

    def test_only_uncovered_firmware_from_windows_counts_as_saved(self):
        covered='qcom/x1p42100/ASUSTeK/zenbook-14-ux3480qa/qcadsp8380.mbn'
        uncovered='qcom/x1e80100/VENDOR/laptop/qcadsp8380.mbn'
        # Windows supplied only the file a package covers: still missing, queued for overwrite confirm.
        self.env['STAGED']=covered
        result=self.run_bash('stage_qualcomm_firmware; render_firmware_notice')
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertIn('say --foreground 1 firmware.none',result.stdout)
        self.assertIn('say firmware.degraded',result.stdout)
        self.assertIn('say firmware.extract',result.stdout)
        # Windows supplied the uncovered file: notice resets cleanly and renders nothing.
        result=self.run_bash(
            f'STAGED="{covered}" stage_qualcomm_firmware; '
            f'STAGED="{uncovered}" stage_qualcomm_firmware; '
            'render_firmware_notice'
        )
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertEqual(result.stdout,'')

    def test_partial_and_bitlocker_firmware_notices(self):
        first='qcom/x1e80100/VENDOR/laptop/qcadsp8380.mbn'
        second='qcom/x1e80100/VENDOR/laptop/qccdsp8380.mbn'
        self.env['MISSING_LIST']=f'{first} {second}'
        self.env['STAGED']=first
        partial=self.run_bash('stage_qualcomm_firmware; render_firmware_notice')
        self.assertEqual(partial.returncode,0,partial.stderr)
        self.assertEqual(
            partial.stdout.splitlines(),
            [
                'say --foreground 1 firmware.partial 1 2',
                'say firmware.degraded',
                'say firmware.extract `sudo qcom-firmware-extract`',
                '',
            ],
        )
        self.env['STAGED']=''
        self.env['STAGE_OUTPUT']='Skipping BitLocker-encrypted partition'
        bitlocker=self.run_bash('stage_qualcomm_firmware; render_firmware_notice')
        self.assertEqual(bitlocker.returncode,0,bitlocker.stderr)
        self.assertEqual(
            bitlocker.stdout.splitlines(),
            [
                'say --foreground 1 firmware.none',
                'say firmware.bitlocker',
                'say firmware.bitlockerHint',
                'say firmware.degraded',
                'say firmware.extract `sudo qcom-firmware-extract`',
                '',
            ],
        )

    def test_confirm_install_renders_firmware_notice_inline(self):
        # confirm_disk_overwrite passes with-firmware-notice to confirm_install.
        code=(ROOT/'configs/airootfs/root/configurator').read_text()
        overwrite_fn=re.search(r'^confirm_disk_overwrite\(\) \{\n.*?^\}\n', code, re.S|re.M).group(0)
        self.assertIn('with-firmware-notice',overwrite_fn)
        # The firmware notice is drawn above the heading.
        with_notice=self.run_bash('''
          stage_qualcomm_firmware
          gum() { return 0; }
          confirm_install "OVERWRITE_HEADING" "PROMPT" with-firmware-notice
        ''')
        self.assertEqual(with_notice.returncode,0,with_notice.stderr)
        lines=with_notice.stdout.splitlines()
        self.assertEqual(lines.count('say --foreground 1 firmware.none'),1)
        self.assertLess(lines.index('say --foreground 1 firmware.none'),lines.index('say OVERWRITE_HEADING'))
        # Ctrl+C (130), which once switched to an unencrypted install, aborts.
        cancelled=self.run_bash('''
          gum() { return 130; }
          confirm_install "OVERWRITE_HEADING" "PROMPT"
          echo "went on"
        ''')
        self.assertEqual(cancelled.returncode,99,cancelled.stderr)
        self.assertNotIn('went on',cancelled.stdout)
        # Without with-firmware-notice (e.g. free-space install), the notice is omitted.
        without_notice=self.run_bash('''
          stage_qualcomm_firmware
          gum() { return 0; }
          confirm_install "FREESPACE_HEADING" "PROMPT"
        ''')
        self.assertEqual(without_notice.returncode,0,without_notice.stderr)
        self.assertNotIn('firmware.none',without_notice.stdout)
        self.assertIn('say FREESPACE_HEADING',without_notice.stdout)

    def test_firmware_root_prefers_mounted_root_image(self):
        # Without /run/omarchy-root/image/usr/lib/firmware, falls back to /usr/lib/firmware.
        result=self.run_bash('stage_qualcomm_firmware')
        self.assertEqual(result.returncode,0,result.stderr)
        calls=(self.root/'fw-root-calls').read_text().splitlines()
        self.assertEqual(calls,['--list-missing /usr/lib/firmware','--stage /usr/lib/firmware'])
        # When the unstripped root image firmware directory exists, both calls use it.
        (self.root/'fw-root-calls').unlink()
        (self.root/'root-image-fw').mkdir()
        result=self.run_bash('stage_qualcomm_firmware')
        self.assertEqual(result.returncode,0,result.stderr)
        calls=(self.root/'fw-root-calls').read_text().splitlines()
        expected=str(self.root/'root-image-fw')
        self.assertEqual(calls,[f'--list-missing {expected}',f'--stage {expected}'])
        # An explicit QCOM_FW_FIRMWARE_ROOT override is preserved.
        (self.root/'fw-root-calls').unlink()
        result=self.run_bash('QCOM_FW_FIRMWARE_ROOT=/custom/fw stage_qualcomm_firmware')
        self.assertEqual(result.returncode,0,result.stderr)
        calls=(self.root/'fw-root-calls').read_text().splitlines()
        self.assertEqual(calls,['--list-missing /custom/fw','--stage /custom/fw'])

    def test_orchestrator_stage_qualcomm_firmware_uses_root_image_firmware(self):
        import sys, types
        from unittest import mock
        sys.path.insert(0,str(ROOT/'configs/airootfs/usr/share/omarchy-iso'))
        sys.modules.setdefault('orchestrator.archinstall_adapter',types.ModuleType('orchestrator.archinstall_adapter'))
        try:
            from orchestrator import phases_impl
        finally:
            sys.path.pop(0)
        root_fw=self.root/'orchestrator-root-fw'
        root_fw.mkdir()
        recorded={}
        def fake_run(cmd, env=None, check=False):
            recorded['cmd']=cmd
            recorded['env']=env
        clean_env={k:v for k,v in os.environ.items() if k!='QCOM_FW_FIRMWARE_ROOT'}
        with mock.patch.dict(os.environ,clean_env,clear=True), \
             mock.patch.object(phases_impl,'LIVE_ROOT_IMAGE_FIRMWARE',root_fw), \
             mock.patch.object(phases_impl.shutil,'which',return_value='/usr/bin/qcom-firmware-extract'), \
             mock.patch.object(phases_impl,'info'), \
             mock.patch.object(phases_impl.subprocess,'run',side_effect=fake_run):
            phases_impl._stage_qualcomm_firmware()
        self.assertEqual(recorded['env']['QCOM_FW_FIRMWARE_ROOT'],str(root_fw))
        # Respects an explicit QCOM_FW_FIRMWARE_ROOT override.
        recorded.clear()
        with mock.patch.dict(os.environ,clean_env|{'QCOM_FW_FIRMWARE_ROOT':'/override/fw'},clear=True), \
             mock.patch.object(phases_impl,'LIVE_ROOT_IMAGE_FIRMWARE',root_fw), \
             mock.patch.object(phases_impl.shutil,'which',return_value='/usr/bin/qcom-firmware-extract'), \
             mock.patch.object(phases_impl,'info'), \
             mock.patch.object(phases_impl.subprocess,'run',side_effect=fake_run):
            phases_impl._stage_qualcomm_firmware()
        self.assertIsNone(recorded['env'])
        # Falls back to default environment when root image firmware dir does not exist.
        recorded.clear()
        with mock.patch.dict(os.environ,clean_env,clear=True), \
             mock.patch.object(phases_impl,'LIVE_ROOT_IMAGE_FIRMWARE',self.root/'missing-fw'), \
             mock.patch.object(phases_impl.shutil,'which',return_value='/usr/bin/qcom-firmware-extract'), \
             mock.patch.object(phases_impl,'info'), \
             mock.patch.object(phases_impl.subprocess,'run',side_effect=fake_run):
            phases_impl._stage_qualcomm_firmware()
        self.assertIsNone(recorded['env'])

    def test_stage_live_qcom_provided_lists_extracts_only_passed_packages(self):
        mirror=self.root/'pkg-mirror'; mirror.mkdir()
        airootfs=self.root/'live-airootfs'; airootfs.mkdir()
        oem_pkg=mirror/'asus-zenbook-a16-firmware-1-3-aarch64.pkg.tar.gz'
        with tarfile.open(oem_pkg,'w:gz') as tar:
            body=b'qcom/glymur/ASUSTeK/UX3607OA/qcadsp8480.mbn\n'
            info=tarfile.TarInfo('usr/share/qcom-firmware-extract/provided.d/asus,zenbook-a16-ux3607oa.list')
            info.size=len(body); tar.addfile(info,io.BytesIO(body))
            other=b'binary'
            info=tarfile.TarInfo('usr/lib/firmware/qcom/glymur/ASUSTeK/UX3607OA/qcadsp8480.mbn.xz')
            info.size=len(other); tar.addfile(info,io.BytesIO(other))
        # A board-support package (no qcom-firmware-* provides) also contributes provided.d lists.
        support_pkg=mirror/'anduril-bluechip-support-1-11-aarch64.pkg.tar.gz'
        with tarfile.open(support_pkg,'w:gz') as tar:
            body=b'qcom/glymur/soccp.mbn\nqcom/glymur/soccp_dtb.mbn\n'
            info=tarfile.TarInfo('usr/share/qcom-firmware-extract/provided.d/anduril,bluechip.list')
            info.size=len(body); tar.addfile(info,io.BytesIO(body))
        # A second resolved OEM package without provided.d must succeed cleanly.
        other_oem=mirror/'other-qcom-firmware-1-1-aarch64.pkg.tar.gz'
        with tarfile.open(other_oem,'w:gz') as tar:
            other=b'fw'
            info=tarfile.TarInfo('usr/lib/firmware/other.bin'); info.size=len(other); tar.addfile(info,io.BytesIO(other))
        # An unrelated linux-firmware-* package in the mirror must not be scanned.
        with tarfile.open(mirror/'linux-firmware-qcom-1-1-any.pkg.tar.gz','w:gz') as tar:
            body=b'should-not-be-extracted\n'
            info=tarfile.TarInfo('usr/share/qcom-firmware-extract/provided.d/unrelated.list')
            info.size=len(body); tar.addfile(info,io.BytesIO(body))
        script=(f'set -euo pipefail\nsource "{ROOT/"builder/qcom-oem-firmware.sh"}"\n'
                f'stage_live_qcom_provided_lists "{airootfs}" "{oem_pkg}" "{support_pkg}" "{other_oem}"\n')
        result=subprocess.run(['bash','-c',script],capture_output=True,text=True)
        self.assertEqual(result.returncode,0,result.stderr)
        extracted=airootfs/'usr/share/qcom-firmware-extract/provided.d/asus,zenbook-a16-ux3607oa.list'
        self.assertTrue(extracted.is_file())
        self.assertEqual(extracted.read_text(),'qcom/glymur/ASUSTeK/UX3607OA/qcadsp8480.mbn\n')
        extracted_support=airootfs/'usr/share/qcom-firmware-extract/provided.d/anduril,bluechip.list'
        self.assertTrue(extracted_support.is_file())
        self.assertEqual(extracted_support.read_text(),'qcom/glymur/soccp.mbn\nqcom/glymur/soccp_dtb.mbn\n')
        self.assertFalse((airootfs/'usr/share/qcom-firmware-extract/provided.d/unrelated.list').exists())
        self.assertFalse((airootfs/'usr/lib/firmware').exists())
        # A corrupt/unreadable package fails loudly instead of being silently ignored.
        bad_pkg=mirror/'corrupt-firmware-1-1-aarch64.pkg.tar.gz'
        bad_pkg.write_bytes(b'not-a-tarball')
        bad_script=(f'set -euo pipefail\nsource "{ROOT/"builder/qcom-oem-firmware.sh"}"\n'
                    f'stage_live_qcom_provided_lists "{airootfs}" "{bad_pkg}"\n')
        bad_result=subprocess.run(['bash','-c',bad_script],capture_output=True,text=True)
        self.assertNotEqual(bad_result.returncode,0)



if __name__=='__main__': unittest.main()
