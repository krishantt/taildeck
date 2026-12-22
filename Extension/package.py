"""Prepare bundles, checking supplied Apple provisioning profiles before signing."""
import os, pathlib, plistlib, shutil, subprocess, sys
root=pathlib.Path("build/ne/Taildeck.app/Contents")
base="np.com.krishant.taildeck"
provider=base+".tunnel"
team=os.getenv("TEAM_ID","TEAMID")
group=team+"."+base+".shared"
identity=os.getenv("SIGN_IDENTITY","-")
if identity=="-" and (os.getenv("APP_PROFILE") or os.getenv("VPN_PROFILE")):
    sys.exit("Set SIGN_IDENTITY to use provisioning profiles.")
def run(*args):
    subprocess.run(args,check=True)
def plist(path,obj):
    path.write_bytes(plistlib.dumps(obj))
def sign(path,entitlements=None):
    args=["codesign","--force","--sign",identity]
    if identity!="-": args+=["--options","runtime"]
    if entitlements: args+=["--entitlements",entitlements]
    run(*args,path)
for binary in ("tailscale","tailscaled"):
    sign(root/"MacOS"/binary)
for vpn in (True,False):
    identifier=provider if vpn else base
    box=root/"Library/SystemExtensions"/(provider+".systemextension")/"Contents" if vpn else root
    info=dict(CFBundleIdentifier=identifier,CFBundleName="Taildeck Tunnel" if vpn else "Taildeck",
              CFBundleExecutable="TaildeckTunnel" if vpn else "Taildeck",CFBundlePackageType="SYSX" if vpn else "APPL",
              CFBundleVersion=os.getenv("BUILD_NUMBER","1"),CFBundleShortVersionString="0.2",LSMinimumSystemVersion="14.0")
    kind="com.apple.developer.networking.networkextension"
    ent={"com.apple.application-identifier":team+"."+identifier,"com.apple.developer.team-identifier":team,
         "com.apple.security.application-groups":[group],kind:["packet-tunnel-provider-systemextension"]}
    if vpn:
        info["NetworkExtension"]={"NEMachServiceName":group+".tunnel","NEProviderClasses":{"com.apple.networkextension.packet-tunnel":"TaildeckProvider"}}
        for k in ("app-sandbox","network.client","network.server"):ent["com.apple.security."+k]=True
    else:
        info.update(LSUIElement=True,NSSystemExtensionUsageDescription="Route connections to devices on your additional tailnets.")
        ent["com.apple.developer.system-extension.install"]=True
    if identity!="-":
        key="VPN_PROFILE" if vpn else "APP_PROFILE"
        if not os.getenv(key):sys.exit("Missing "+key)
        profile=pathlib.Path(os.environ[key]).expanduser()
        data=plistlib.loads(subprocess.check_output(["security","cms","-D","-i",str(profile)]))
        allowed=data["Entitlements"]
        if allowed.get("com.apple.application-identifier")!=ent["com.apple.application-identifier"]:
            sys.exit(key+" does not match "+ent["com.apple.application-identifier"])
        modes=allowed.get(kind,[])
        mode=next((m for m in ("packet-tunnel-provider-systemextension","packet-tunnel-provider") if m in modes),None)
        if not mode:sys.exit(key+" is missing the packet tunnel entitlement")
        ent[kind]=[mode]
        if not vpn and not allowed.get("com.apple.developer.system-extension.install"):sys.exit("Missing system extension installation entitlement")
        shutil.copyfile(profile,box/"embedded.provisionprofile")
    plist(box/"Info.plist",info)
    path=pathlib.Path("build/ne")/(identifier+".entitlements")
    plist(path,ent)
    sign(box.parent,path if identity!="-" else None)
run("codesign","--verify","--deep","--strict",root.parent)
if identity=="-":print("Ad hoc test build only. Activation requires Apple provisioning.")
