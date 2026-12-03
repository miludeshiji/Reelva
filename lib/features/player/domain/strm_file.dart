const strmExtension = 'strm';

bool isStrmFile(String fileName) =>
    fileName.toLowerCase().endsWith('.$strmExtension');
