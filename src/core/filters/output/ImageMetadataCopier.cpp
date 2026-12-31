#include "ImageMetadataCopier.h"

#include <exiv2/exiv2.hpp>
#include <iostream>

#if EXIV2_TEST_VERSION(0,28,0)
typedef Exiv2::Image::UniquePtr ExivUniquePtr;
#else
typedef Exiv2::Image::AutoPtr ExivUniquePtr;
#endif

// Exiv2 0.28 removed the std::wstring overload of ImageFactory::open().
#if defined(_WIN32) && !EXIV2_TEST_VERSION(0,28,0)
static std::wstring exiv2Path(const QString& path)
{
    return path.toStdWString();
}
#else
static std::string exiv2Path(const QString& path)
{
    return path.toStdString();
}
#endif

bool
ImageMetadataCopier::iccProfileDefined(const QString& filename)
{
    const ExivUniquePtr src_image = Exiv2::ImageFactory::open(exiv2Path(filename));
    if (src_image.get()) {
        src_image->readMetadata();
        return src_image->iccProfileDefined();
    }
    return false;
}

bool
ImageMetadataCopier::copyMetadata(const QString& src_img,
                                  const QString& dst_img)
{
    try
    {
        const ExivUniquePtr src_image = Exiv2::ImageFactory::open(exiv2Path(src_img));

        if (src_image.get()) {
            src_image->readMetadata();

            if (src_image->iccProfileDefined()) {
                src_image->iccProfile();
                const ExivUniquePtr dst_image = Exiv2::ImageFactory::open(exiv2Path(dst_img));
                dst_image->readMetadata();
#if EXIV2_TEST_VERSION(0,28,0)
                Exiv2::DataBuf profile = src_image->iccProfile();
                dst_image->setIccProfile(std::move(profile));
#else
                dst_image->setIccProfile(*src_image->iccProfile());
#endif
                dst_image->writeMetadata();
                return true;
            }
        }
    }
    catch (Exiv2::Error& e) {
        std::cout << "Caught Exiv2 exception '" << e.what() << "'\n";
        return false;
    }
    return false;
}
