#!/usr/bin/env python3
"""Generate the app-only Xcode project. Tests are standalone CLI executables."""
from pathlib import Path
from hashlib import sha1
import json
import argparse
import subprocess
import re
root=Path(__file__).resolve().parents[1]
project=root/'PaperReader.xcodeproj'
project.mkdir(exist_ok=True)
def uid(s):return sha1(s.encode()).hexdigest()[:24].upper()
def q(s):return json.dumps(str(s),ensure_ascii=False)
parser=argparse.ArgumentParser(description=__doc__)
parser.add_argument('--team',help='Explicitly set DEVELOPMENT_TEAM; otherwise preserve existing signing settings')
parser.add_argument('--bundle-id',help='Explicitly set Bundle Identifier; otherwise preserve the existing identifier')
args=parser.parse_args()
if args.team is not None and args.team and not re.fullmatch(r'[A-Za-z0-9]{10}',args.team):
    parser.error('--team must be a 10-character Apple Team ID, or an empty string to clear it')
if args.bundle_id is not None and not re.fullmatch(r'[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+',args.bundle_id):
    parser.error('--bundle-id must be a reverse-DNS bundle identifier')
previous={}
existing=project/'project.pbxproj'
if existing.exists():
    try:
        data=subprocess.run(['plutil','-convert','json','-o','-',str(existing)],check=True,capture_output=True,text=True)
        previous=json.loads(data.stdout).get('objects',{})
    except (OSError,subprocess.CalledProcessError,ValueError):
        parser.error('Cannot read the existing project. Signing settings were not overwritten; repair or move the project first.')
previous_app={name:previous.get(uid('app'+name),{}).get('buildSettings',{}) for name in ['Debug','Release']}
def preserved_setting(name,key,fallback):
    current=previous_app[name].get(key)
    if current:return current
    others={v.get(key) for v in previous_app.values() if v.get(key)}
    return next(iter(others)) if len(others)==1 else fallback
objects=[]
def obj(key,isa,**v):
    body=' '.join(k+' = '+val+';' for k,val in v.items())
    objects.append(f'{uid(key)} = {{ isa = {isa}; {body} }};')
    return uid(key)
def arr(items):return '('+','.join(items)+');' if False else '('+','.join(items)+')'
def settings(d):return '{'+' '.join(k+' = '+(v if isinstance(v,str) and v.startswith('(') else q(v))+';' for k,v in d.items())+'}'
source_files=sorted((root/'Sources').glob('*.swift'))
source_files.append(root/'..'/'macnative'/'Sources'/'DeskLedger.swift')
def files(paths,prefix):
    refs=[];builds=[]
    for p in paths:
        k=prefix+'/'+p.name
        refs.append(obj(k,'PBXFileReference',lastKnownFileType='sourcecode.swift',path=q(str(p.relative_to(root))),sourceTree=q('<group>')))
        builds.append(obj(k+' build','PBXBuildFile',fileRef=uid(k)))
    return refs,builds
srefs,sbuilds=files(source_files,'src')
rrefs=[];rbuilds=[]
for p in sorted((root/'Resources').iterdir()):
    k='resource/'+p.name
    resource_type='folder.assetcatalog' if p.suffix=='.xcassets' else 'folder' if p.is_dir() else 'text'
    rrefs.append(obj(k,'PBXFileReference',lastKnownFileType=resource_type,path=q(str(p.relative_to(root))),sourceTree=q('<group>')))
    rbuilds.append(obj(k+' build','PBXBuildFile',fileRef=uid(k)))
appref=obj('app-product','PBXFileReference',explicitFileType='wrapper.application',includeInIndex='0',path=q('PaperReader.app'),sourceTree='BUILT_PRODUCTS_DIR')
products=obj('products','PBXGroup',children=arr([appref]),name=q('Products'),sourceTree=q('<group>'))
main=obj('root','PBXGroup',children=arr(srefs+rrefs+[products]),sourceTree=q('<group>'))
for kind,items in [('sources',sbuilds),('resources',rbuilds)]:
    obj(kind,'PBXResourcesBuildPhase' if kind=='resources' else 'PBXSourcesBuildPhase',buildActionMask='2147483647',files=arr(items),runOnlyForDeploymentPostprocessing='0')
corePackage=obj('reader-core-package','XCLocalSwiftPackageReference',relativePath=q('../swiftcore/ReaderCore'))
coreProduct=obj('reader-core-product','XCSwiftPackageProductDependency',package=corePackage,productName=q('ReaderCore'))
coreBuild=obj('reader-core-build','PBXBuildFile',productRef=coreProduct)
syncPackage=obj('sync-package','XCLocalSwiftPackageReference',relativePath=q('../swiftcore/ReaderSync'))
syncProduct=obj('sync-product','XCSwiftPackageProductDependency',package=syncPackage,productName=q('ReaderSync'))
syncBuild=obj('sync-build','PBXBuildFile',productRef=syncProduct)
obj('frameworks','PBXFrameworksBuildPhase',buildActionMask='2147483647',files=arr([coreBuild,syncBuild]),runOnlyForDeploymentPostprocessing='0')
base={'IPHONEOS_DEPLOYMENT_TARGET':'27.0','SDKROOT':'iphoneos','SWIFT_VERSION':'5.0','CLANG_ENABLE_MODULES':'YES','ENABLE_USER_SCRIPT_SANDBOXING':'YES'}
app={'PRODUCT_BUNDLE_IDENTIFIER':'io.github.alpsiyh.paperreader.ios','PRODUCT_NAME':'$(TARGET_NAME)','PRODUCT_MODULE_NAME':'PaperReader','TARGETED_DEVICE_FAMILY':'1,2','CODE_SIGN_STYLE':'Automatic','DEVELOPMENT_TEAM':'','INFOPLIST_FILE':'Info.plist','GENERATE_INFOPLIST_FILE':'NO','SWIFT_EMIT_LOC_STRINGS':'YES','LD_RUNPATH_SEARCH_PATHS':'("$(inherited)","@executable_path/Frameworks")'}
app['ASSETCATALOG_COMPILER_APPICON_NAME']='AppIcon'
for group,d in [('project',base),('app',app)]:
    configs=[]
    for name in ['Debug','Release']:
        values=d.copy()
        if group=='app':
            values['DEVELOPMENT_TEAM']=args.team if args.team is not None else preserved_setting(name,'DEVELOPMENT_TEAM','')
            values['PRODUCT_BUNDLE_IDENTIFIER']=args.bundle_id if args.bundle_id is not None else preserved_setting(name,'PRODUCT_BUNDLE_IDENTIFIER',app['PRODUCT_BUNDLE_IDENTIFIER'])
        if group=='project':values.update(ONLY_ACTIVE_ARCH='YES' if name=='Debug' else 'NO',SWIFT_OPTIMIZATION_LEVEL='-Onone' if name=='Debug' else '-O',DEBUG_INFORMATION_FORMAT='dwarf' if name=='Debug' else 'dwarf-with-dsym',ENABLE_TESTABILITY='YES' if name=='Debug' else 'NO',SWIFT_ACTIVE_COMPILATION_CONDITIONS='DEBUG READER_APP' if name=='Debug' else 'READER_APP')
        configs.append(obj(group+name,'XCBuildConfiguration',buildSettings=settings(values),name=q(name)))
    obj(group+'configs','XCConfigurationList',buildConfigurations=arr(configs),defaultConfigurationIsVisible='0',defaultConfigurationName=q('Release'))
obj('target','PBXNativeTarget',buildConfigurationList=uid('appconfigs'),buildPhases=arr([uid('sources'),uid('frameworks'),uid('resources')]),buildRules='()',dependencies='()',packageProductDependencies=arr([coreProduct,syncProduct]),name=q('PaperReader'),productName=q('PaperReader'),productReference=appref,productType=q('com.apple.product-type.application'))
obj('project','PBXProject',attributes='{LastUpgradeCheck = 2700; BuildIndependentTargetsInParallel = YES;}',buildConfigurationList=uid('projectconfigs'),compatibilityVersion=q('Xcode 14.0'),developmentRegion=q('zh-Hans'),hasScannedForEncodings='0',knownRegions='("zh-Hans",en,Base)',mainGroup=main,packageReferences=arr([corePackage,syncPackage]),productRefGroup=products,projectDirPath=q(''),projectRoot=q(''),targets=arr([uid('target')]))
(project/'project.pbxproj').write_text('// !$*UTF8*$!\n{archiveVersion = 1; classes = {}; objectVersion = 56; objects = {\n'+'\n'.join(objects)+'\n}; rootObject = '+uid('project')+'; }\n')
schemes=project/'xcshareddata/xcschemes';schemes.mkdir(parents=True,exist_ok=True)
def buildable(target,name):return f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{uid(target)}" BuildableName="{name}" BlueprintName="{name.split(".")[0]}" ReferencedContainer="container:PaperReader.xcodeproj"/>'
appbuild=buildable('target','PaperReader.app')
(schemes/'PaperReaderTests.xcscheme').unlink(missing_ok=True)
for name,demo in [('PaperReader',False),('PaperReader-Demo',True)]:
    scheme=f'''<?xml version="1.0" encoding="UTF-8"?><Scheme LastUpgradeVersion="2700" version="1.3"><BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="NO" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{appbuild}</BuildActionEntry></BuildActionEntries></BuildAction><LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0">{appbuild}</BuildableProductRunnable>{'<CommandLineArguments><CommandLineArgument argument="--demo" isEnabled="YES"/></CommandLineArguments>' if demo else ''}</LaunchAction><ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"><BuildableProductRunnable runnableDebuggingMode="0">{appbuild}</BuildableProductRunnable></ProfileAction><AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/></Scheme>'''
    (schemes/(name+'.xcscheme')).write_text(scheme)
print(f'Project generated: {len(source_files)} app sources; standalone tests excluded')
