[main]
discussion = true
opendiscussion = false
password = true
fileupload = true
burnafterreadingselected = false
defaultformatter = "plaintext"
sizelimit = 52428800   ; максимальный размер в байтах (здесь 10 МБ)
template = "bootstrap"

[expire]
default = "1week"

[traffic]
limit = 10

[purge]
limit = 300
batchsize = 10

[model]
class = Filesystem
[model_options]
dir = PATH "data"
