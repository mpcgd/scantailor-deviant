/*
    Scan Tailor - Interactive post-processing tool for scanned pages.
    Copyright (C)  Joseph Artsimovich <joseph.artsimovich@gmail.com>

    This program is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation, either version 3 of the License, or
    (at your option) any later version.

    This program is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU General Public License for more details.

    You should have received a copy of the GNU General Public License
    along with this program.  If not, see <http://www.gnu.org/licenses/>.
*/

#ifndef IMAGEPROC_UPSCALING_KERNELS_H_
#define IMAGEPROC_UPSCALING_KERNELS_H_

#include <QSize>
#include <QTransform>
#include <stdint.h>

class QRect;

namespace imageproc
{

class OutsidePixels;

namespace upscaling
{

enum class Kernel
{
    CatmullRom,
    Mitchell
};

bool isUpscalingTransform(QTransform const& inv_xform);

bool canUseUpscalingPath(
    QTransform const& inv_xform,
    OutsidePixels const& outside_pixels,
    QSizeF const& min_mapping_area);

void bicubicGray(
    uint8_t const* src_data, int src_stride, QSize src_size,
    uint8_t* dst_data, int dst_stride,
    QTransform const& inv_xform, QRect const& dst_rect,
    uint8_t outside_color, int outside_flags, Kernel kernel);

void bicubicRGB32(
    uint32_t const* src_data, int src_stride, QSize src_size,
    uint32_t* dst_data, int dst_stride,
    QTransform const& inv_xform, QRect const& dst_rect,
    uint32_t outside_color, int outside_flags, Kernel kernel);

void bicubicARGB32(
    uint32_t const* src_data, int src_stride, QSize src_size,
    uint32_t* dst_data, int dst_stride,
    QTransform const& inv_xform, QRect const& dst_rect,
    uint32_t outside_color, int outside_flags, Kernel kernel);

void bilinearGray(
    uint8_t const* src_data, int src_stride, QSize src_size,
    uint8_t* dst_data, int dst_stride,
    QTransform const& inv_xform, QRect const& dst_rect,
    uint8_t outside_color, int outside_flags);

void bilinearRGB32(
    uint32_t const* src_data, int src_stride, QSize src_size,
    uint32_t* dst_data, int dst_stride,
    QTransform const& inv_xform, QRect const& dst_rect,
    uint32_t outside_color, int outside_flags);

void bilinearARGB32(
    uint32_t const* src_data, int src_stride, QSize src_size,
    uint32_t* dst_data, int dst_stride,
    QTransform const& inv_xform, QRect const& dst_rect,
    uint32_t outside_color, int outside_flags);

} // namespace upscaling

} // namespace imageproc

#endif
