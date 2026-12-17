# Serves src/ on 127.0.0.1:34875 so the Studio loader's "Recarregar" button can fetch DevicePreview.lua.
python -m http.server 34875 --bind localhost --directory "$PSScriptRoot\src"
