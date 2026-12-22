#ifndef ElegantOTAWebpage_h
#define ElegantOTAWebpage_h

// wadamesh: a plain upload page in place of ElegantOTA's 54 KB (gzipped) Vue app, which
// sat in every ESP32-S3 image for the rarely used `ota start` command. Same endpoint and
// field name. It sends no MD5 (the original page worked that out in script): the upload
// handler accepts one but no longer insists, and the updater checks the image's own
// SHA-256 before it boots it.
const char ELEGANT_HTML[] PROGMEM = R"HTML(<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Firmware update</title><style>
body{font:16px system-ui,sans-serif;max-width:26rem;margin:2rem auto;padding:0 1rem;background:#12161c;color:#e8edf2}
button,input{font:inherit;margin:.6rem 0;width:100%;box-sizing:border-box}button{padding:.7rem;border:0;border-radius:.5rem;background:#2f7de1;color:#fff}
button:disabled{opacity:.5}progress{width:100%}small{color:#9aa7b4}</style></head><body>
<h2>Firmware update</h2><small id="i"></small>
<input type="file" id="f" accept=".bin"><button id="b">Upload</button>
<progress id="p" max="1" value="0" hidden></progress><p id="s">Pick the app image, not the one named "merged".</p>
<script>
var $=function(x){return document.getElementById(x)};
fetch("/update/identity").then(function(r){return r.json()}).then(function(d){$("i").textContent=d.id+", "+d.hardware});
$("b").onclick=function(){var f=$("f").files[0];if(!f)return;
if(/merged/i.test(f.name)){$("s").textContent="That is the merged image. Pick the one without merged in its name.";return}
var d=new FormData,x=new XMLHttpRequest;d.append("firmware",f,"firmware");$("b").disabled=true;$("p").hidden=false;
x.upload.onprogress=function(e){$("p").value=e.loaded/e.total;$("s").textContent="Uploading "+Math.round(100*e.loaded/e.total)+"%"};
x.onload=function(){var ok=x.status==200;$("s").textContent=ok?"Done. The device restarts with the new firmware.":"Failed: "+x.responseText;$("b").disabled=ok};
x.onerror=function(){$("s").textContent="The connection was lost. Check the device before trying again.";$("b").disabled=false};
x.open("POST","/update");x.send(d)};
</script></body></html>)HTML";

#endif
